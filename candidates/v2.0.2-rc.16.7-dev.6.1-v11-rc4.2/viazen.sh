#!/usr/bin/env bash
# ViaZen V2.0.2 Ultimate RC.16.7-dev.6.1 | Mihomo V1.1.0-RC4.2
set -euo pipefail
umask 077
# Bootstrap works before Python 3 exists. Retry only positively identified APT lock contention.
_vz_apt_lock_contention() {
    local log="$1" line found=0
    local primary='^(E: |Waiting for cache lock: )Could not get lock (/var/lib/dpkg/lock(-frontend)?|/var/lib/apt/lists/lock|/var/cache/apt/archives/lock)([.]? It is held by process [1-9][0-9]*([[:space:]].*)?| - open [(]11: Resource temporarily unavailable[)])$'
    local secondary='^E: (Unable to acquire the dpkg frontend lock [(]/var/lib/dpkg/lock-frontend[)], is another process using it[?]|Unable to lock the administration directory [(]/var/lib/dpkg/[)], is another process using it[?]|Unable to lock directory (/var/lib/apt/lists/|/var/cache/apt/archives/))$'
    while IFS= read -r line; do
        case "$line" in
            E:*|Waiting\ for\ cache\ lock:*)
                if [[ "$line" =~ $primary ]]; then
                    found=1
                elif [[ "$line" =~ $secondary ]]; then
                    :
                else
                    return 1
                fi
                ;;
            W:\ Failed\ to\ fetch*|W:\ Some\ index\ files\ failed*|dpkg:\ error:*) return 1 ;;
        esac
    done < <(tr '\r' '\n' < "$log")
    [[ "$found" -eq 1 ]]
}
_vz_bootstrap_apt() {
    local action="$1"
    shift
    local deadline=$((SECONDS+180)) remaining slice rc log run_timeout=900
    local -a stat
    if [[ "$action" == update ]]; then run_timeout=600; fi
    log="$(mktemp)" || return 1
    echo "APT 基础依赖：若其他系统更新正在占锁，将安全等待最多 180 秒。" >&2
    while :; do
        remaining=$((deadline-SECONDS))
        if [[ "$remaining" -lt 0 ]]; then remaining=0; fi
        slice=$((remaining<10 ? remaining : 10))
        if LC_ALL=C DEBIAN_FRONTEND=noninteractive timeout --foreground "$((run_timeout+slice))s" apt-get -o "DPkg::Lock::Timeout=$slice" "$action" "$@" 2>&1 | tee "$log"; then
            rm -f -- "$log"
            return 0
        else
            stat=("${PIPESTATUS[@]}")
            rc="${stat[0]}"
            if [[ "${stat[1]}" -ne 0 ]]; then
                if [[ "$rc" -eq 0 ]]; then rc="${stat[1]}"; fi
                rm -f -- "$log"
                return "$rc"
            fi
        fi
        if [[ "$rc" -ne 100 ]] || ! _vz_apt_lock_contention "$log"; then
            rm -f -- "$log"
            return "$rc"
        fi
        remaining=$((deadline-SECONDS))
        if [[ "$remaining" -le 0 ]]; then
            echo "APT 锁等待已达 180 秒（返回码 100）。保留系统更新，勿删除锁或终止进程；等待其结束后重新执行安装脚本（已部署则菜单 01 续接）。" >&2
            rm -f -- "$log"
            return 100
        fi
        echo "APT 正在被其他进程合法占用；剩余最多 ${remaining} 秒，自动等待并重试。" >&2
        sleep "$((remaining<2 ? remaining : 2))"
    done
}
# Platform gate is before package-manager writes, shared by one-line bootstrap.
_vz_platform_policy() {
    case "$1/$2/$3" in
        debian/12/x86_64|debian/13/x86_64|ubuntu/24.04/x86_64|ubuntu/26.04/x86_64) printf '%s\n' existing ;;
        ubuntu/22.04/x86_64) printf '%s\n' lab ;;
        *) printf '%s\n' blocked ;;
    esac
}
_vz_platform_identity() {
    _vz_os= _vz_ver=
    while IFS='=' read -r _vz_key _vz_value; do
        _vz_value=${_vz_value#\"}
        _vz_value=${_vz_value%\"}
        _vz_value=${_vz_value#\'}
        _vz_value=${_vz_value%\'}
        case "$_vz_key" in
            ID) _vz_os=$_vz_value ;;
            VERSION_ID) _vz_ver=$_vz_value ;;
        esac
    done < /etc/os-release
    _vz_arch=$(uname -m)
    _vz_policy=$(_vz_platform_policy "$_vz_os" "$_vz_ver" "$_vz_arch")
}
_vz_platform_identity
if [[ "${1:-}" == compatibility ]]; then
    printf 'ViaZen platform: ID=%s VERSION_ID=%s ARCH=%s STATUS=%s\n' "$_vz_os" "$_vz_ver" "$_vz_arch" "$_vz_policy"
    printf '%s\n' 'existing = previously supported; lab = not released; blocked = unsupported. No changes made.'
    exit 0
fi
[[ "$_vz_policy" == existing ]] || { printf 'ViaZen: unsupported or unverified platform %s/%s/%s; no changes made.\n' "$_vz_os" "$_vz_ver" "$_vz_arch" >&2; exit 1; }


if [[ "$(id -u)" -eq 0 ]] && command -v apt-get >/dev/null 2>&1; then
    _vz_pkgs=()
    command -v python3 >/dev/null 2>&1 || _vz_pkgs+=(python3)
    command -v curl >/dev/null 2>&1 || _vz_pkgs+=(curl)
    command -v openssl >/dev/null 2>&1 || _vz_pkgs+=(openssl)
    { command -v ip >/dev/null 2>&1 && command -v ss >/dev/null 2>&1; } || _vz_pkgs+=(iproute2)
    [[ -f /etc/ssl/certs/ca-certificates.crt ]] || _vz_pkgs+=(ca-certificates)
    if [[ ${#_vz_pkgs[@]} -gt 0 ]]; then
        echo "正在自动补齐基础依赖：${_vz_pkgs[*]} ..." >&2
        _vz_bootstrap_apt update -qq
        _vz_bootstrap_apt install -y -qq "${_vz_pkgs[@]}"
    fi
fi
command -v python3 >/dev/null || { echo '请先通过系统软件源安装 Python 3.11 或更高版本。' >&2; exit 1; }
unset VIAZEN_TTY
if [[ -t 0 && -t 1 ]]; then
    exec 3<&0
    export VIAZEN_TTY=3
fi
exec python3 - "$0" "$@" <<'PY'
import base64
from collections import Counter
import contextlib
import copy
import fcntl
import functools
import getpass
import hashlib
import hmac
import http.cookiejar
import http.client
import http.server
import ipaddress
import json
import os
import platform
import pwd
import re
import secrets
import shlex
import shutil
import signal
import socket
import sqlite3
import ssl
import stat
import subprocess
import sys
import tarfile
import tempfile
import termios
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from pathlib import Path

VERSION = "1.0"
RELEASE = "2.0.2"
CDN_PORTS = (2053, 2083, 2087, 2096, 8443)
ENTRY_NAMES = {"direct": "直连", "domain": "新增灰云域名", "cdn": "Cloudflare CDN", "tunnel": "Cloudflare Named Tunnel"}
SUI_VERSION = "1.6.9"
CORE_VERSION = "1.14.6"
OLD_SUI = ("1.6.8","1.14.4")
SUI_SHA256 = "a9c54c4b2f31c827150e712b4a1c54ebae5d2c50b072260c66a9b0ac436957bd"
SUI_URL = "https://github.com/alireza0/s-ui/releases/download/v1.6.9/s-ui-linux-amd64.tar.gz"
BASE = Path("/etc/viazen")
STATE = BASE / "state.json"
WIZARD_PLAN = BASE / "install-plan.json"
FEDSTATE = BASE / "federation.json"
FED_LOCK = BASE / "federation.lock"
FED_INVITE_PENDING = BASE / "pending-fed-invite"
FED_JOIN_PENDING = BASE / "federation-join.json"
FED_LEGACY_JOURNAL = BASE / "fed-legacy-migration.json"
FED_SERVICE = "viazen-federation.service"
FED_MAX_BODY = 256 * 1024
FED_SCHEMA = 2
FED_MAX_MEMBERS = 64
FED_MAX_REMOVED = 256
FED_MAX_INVITES = 256
FED_SKEW_SECONDS = 120
FED_NONCE_TTL = 300
FED_INVITE_TTL = 1800
FED_SYNC_INTERVAL = 60
FED_ALLOW_LOOPBACK = False
FED_SSL_CONTEXT = None
DB = Path("/var/lib/viazen-sui")
CERTS = Path("/etc/viazen-tls")
ACME = BASE / "acme"
BIN = Path("/usr/local/s-ui/sui")
SCRIPT = Path("/usr/local/lib/viazen/viazen.sh")
GUARD = BASE / "firewall.nft"
UNITS = Path("/etc/systemd/system")
GUARD_UNIT = UNITS / "viazen-guard.service"
LOCK_FILE = Path("/run/lock/viazen.lock")
TRIAL_STATE = Path("/run/viazen-firewall-trial.json")
TRIAL_RULES = Path("/run/viazen-firewall-rescue.nft")
SUI_UNIT = UNITS / "s-ui.service"
SUI_OVERRIDE = UNITS / "s-ui.service.d/60-viazen.conf"
ACCOUNT = "viazen-sui"
NAMES = {
    "hy2": ("Hysteria2", "hysteria2", "udp"),
    "tuic": ("TUIC v5", "tuic", "udp"),
    "reality": ("VLESS TCP + REALITY + XTLS-Vision", "vless", "tcp"),
    "tls-vision": ("VLESS TCP + TLS + XTLS-Vision", "vless", "tcp"),
    "anytls": ("AnyTLS", "anytls", "tcp"),
    "naive": ("NaiveProxy HTTP/2", "naive", "tcp"),
    "ss2022": ("Shadowsocks 2022", "shadowsocks", "both"),
    "ws": ("VLESS WebSocket + TLS", "vless", "tcp"),
    "trojan": ("Trojan TCP + TLS", "trojan", "tcp"),
    "reality-grpc": ("VLESS gRPC + REALITY", "vless", "tcp"),
    "vless-grpc": ("VLESS gRPC + TLS", "vless", "tcp"),
    "trojan-ws": ("Trojan WebSocket + TLS", "trojan", "tcp"),
}
LIGHT = ("hy2", "tuic", "reality")
LOCAL_TESTED = ("hy2", "tuic", "reality", "anytls", "naive", "ss2022", "ws")
ALL_COMPATIBLE = (*LOCAL_TESTED, "trojan", "trojan-ws", "reality-grpc", "tls-vision", "vless-grpc")
IP_CANDIDATES = ("ss2022", "reality", "ws", "trojan", "hy2", "tuic", "anytls", "tls-vision")
SMART_DOMAIN = ("reality", "tls-vision", "hy2", "anytls", "naive")
SMART_IP = ("reality", "hy2")
IP_LIGHT = ("reality", "ss2022")
REALITY_CANDIDATES = (
    "aws.amazon.com", "curl.se", "images.nvidia.com", "openssl-library.org", "ubuntu.com",
    "vs.aws.amazon.com", "www.amazon.com", "www.amd.com", "www.apache.org", "www.apple.com",
    "www.debian.org", "www.freebsd.org", "www.gnu.org", "www.icloud.com", "www.intel.com",
    "www.kernel.org", "www.mozilla.org", "www.nvidia.com", "www.oracle.com", "www.postgresql.org",
    "www.python.org", "www.sony.com", "www.tesla.com", "www.xbox.com", "xp.apple.com",
)
REALITY_SNAPSHOT_DATE = "2026-12-10"
REALITY_SOURCE = "https://raw.githubusercontent.com/afeinet/sni-test/main/sni.sh"
REALITY_CACHE_TTL = 24 * 60 * 60
REALITY_SOURCE_LIMIT = 64 * 1024
PROTOCOL_USAGE = {
    "reality": ("主力日常", "用于日常办公和网页浏览，无需自有域名证书。"),
    "tls-vision": ("主力备用", "使用受信证书直连自有域名，适合支持 Vision 的客户端。"),
    "hy2": ("大流量下载", "视频或大文件下载时可尝试，需客户端和 UDP 网络支持。"),
    "anytls": ("直连备用", "主力连接异常时可尝试，需客户端支持 AnyTLS。"),
    "naive": ("备用协议", "基于 HTTP/2 的补充连接，需兼容客户端。"),
    "trojan": ("经典兼容", "适用于支持 Trojan 的传统客户端、设备及路由器。"),
    "ws": ("兼容备用", "适用于支持 WebSocket 传输的客户端。"),
    "reality-grpc": ("传输备用", "另一种 REALITY 传输方式，不使用 Vision 流控。"),
    "vless-grpc": ("HTTP2备用", "适用于有 HTTP/2 传输需求且支持 gRPC 的客户端。"),
    "trojan-ws": ("经典备用", "适用于支持 Trojan WebSocket 的客户端。"),
    "tuic": ("高频交互", "可在客户端和 UDP 网络均适用时尝试实时交互。"),
    "ss2022": ("专项连接", "适合专项连接及支持相应加密算法的客户端。"),
}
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


class FedPeersUnreachable(Stop):
    pass


class PrerequisitePending(Stop):
    pass


class DeploymentDNSPending(PrerequisitePending):
    pass


class CloudflareAuthorization(Stop):
    pass


class SessionEnded(KeyboardInterrupt):
    pass


def session_ended(_signal, _frame):
    raise SessionEnded


class HTTPSOnly(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if urllib.parse.urlsplit(newurl).scheme != "https":
            raise Stop("已拒绝非 HTTPS 重定向。")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


APT_LOCK_WAIT_SECONDS=180
APT_LOCK_SLICE_SECONDS=10
APT_LOCK_PRIMARY=re.compile(
    r"^(?:E: |Waiting for cache lock: )Could not get lock (/var/lib/dpkg/lock(?:-frontend)?|/var/lib/apt/lists/lock|/var/cache/apt/archives/lock)"
    r"(?:\.? It is held by process [1-9][0-9]*(?:\s.*)?| - open \(11: Resource temporarily unavailable\))$")
APT_LOCK_SECONDARY=re.compile(
    r"^E: (?:Unable to acquire the dpkg frontend lock \(/var/lib/dpkg/lock-frontend\), is another process using it\?"
    r"|Unable to lock the administration directory \(/var/lib/dpkg/\), is another process using it\?"
    r"|Unable to lock directory (?:/var/lib/apt/lists/|/var/cache/apt/archives/))$")


def apt_lock_contended(result):
    """Only retry explicit lock contention from apt-get rc100, not mixed or unrelated errors."""
    if result.returncode!=100:
        return False
    text=b"\n".join((result.stdout or b"",result.stderr or b"")).decode("utf-8","replace")
    seen=False
    for line in text.splitlines():
        if line.startswith(("E:","Waiting for cache lock: ")):
            if APT_LOCK_PRIMARY.fullmatch(line):
                seen=True
            elif not APT_LOCK_SECONDARY.fullmatch(line):
                return False
        elif line.startswith(("W: Failed to fetch","W: Some index files failed","dpkg: error:")):
            return False
    return seen


def apt_lock_operation(args, *, name=None, live=False, check=True, env=None, timeout=120,
                       lock_wait=APT_LOCK_WAIT_SECONDS):
    """Bound lock wait separately from legitimate package execution. APT owns the locks."""
    label=name or args[0]
    plain=[]
    i=0
    while i<len(args):
        arg=str(args[i])
        if arg=="-o" and i+1<len(args) and str(args[i+1]).startswith("DPkg::Lock::Timeout="):
            i+=2;continue
        if arg.startswith("-oDPkg::Lock::Timeout="):
            i+=1;continue
        plain.append(arg);i+=1
    action="install" if "install" in plain[1:] else "update"
    work_timeout=max(timeout,900 if action=="install" else 600)
    deadline=time.monotonic()+lock_wait
    command_env=dict(os.environ if env is None else env,LC_ALL="C",DEBIAN_FRONTEND="noninteractive")
    print(f"APT {action}：若其他系统更新正在占锁，将安全等待最多 {lock_wait} 秒。",flush=True)
    while True:
        remaining=max(0,deadline-time.monotonic())
        native_wait=min(APT_LOCK_SLICE_SECONDS,int(remaining))
        command=[plain[0],"-o",f"DPkg::Lock::Timeout={native_wait}",*plain[1:]]
        try:
            result=subprocess.run(command,capture_output=True,timeout=work_timeout+native_wait,check=False,env=command_env)
        except (OSError,subprocess.TimeoutExpired) as exc:
            raise Stop(f"{label} 无法运行或超时；请先核对软件包管理器状态再续接，不会自动重复操作。") from exc
        if live or result.returncode!=0:
            for data,stream in ((result.stdout,sys.stdout),(result.stderr,sys.stderr)):
                if data:
                    print(data.decode("utf-8","replace"),end="",file=stream,flush=True)
        if result.returncode==0:
            return result
        if not apt_lock_contended(result):
            if check:
                raise Stop(f"{label} 失败（返回码 {result.returncode}）。")
            return result
        remaining=deadline-time.monotonic()
        if remaining<=0:
            message=(f"APT 锁等待已达 {lock_wait} 秒（返回码 {result.returncode}）。保留系统更新，勿删除锁或终止进程；"
                     "等待其结束后从菜单 01 续接（未完成基础依赖则重新执行安装脚本）。")
            print(message,file=sys.stderr,flush=True)
            if check:
                raise Stop(message)
            return result
        print(f"APT 正在被其他进程合法占用；剩余最多 {max(1,int(remaining+0.999))} 秒，自动等待并重试。",flush=True)
        time.sleep(min(2,remaining))


def operation(args, *, name=None, live=False, check=True, env=None, timeout=120):
    if str(args[0])=="apt-get" and any(str(arg) in ("install","update") for arg in args[1:]):
        return apt_lock_operation(args,name=name,live=live,check=check,env=env,timeout=timeout)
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


ANSI_CODES={"green":"\033[32m","yellow":"\033[33m","red":"\033[31m","cyan":"\033[36m","dim":"\033[90m","bold":"\033[1m"}


def ansi_enabled():
    return sys.stdout.isatty() and not os.environ.get("NO_COLOR") and os.environ.get("TERM","")!="dumb"


def c_text(text,color):
    if not color or not ansi_enabled():
        return text
    return f"{ANSI_CODES.get(color,'')}{text}\033[0m"


def fmt_duration(seconds):
    total=max(0,int(round(seconds)))
    hours,rem=divmod(total,3600)
    minutes,secs=divmod(rem,60)
    if hours:
        return f"{hours:02d}时{minutes:02d}分{secs:02d}秒"
    return f"{minutes:02d}分{secs:02d}秒"


def progress_bar(percent,width=20,color=None):
    pct=max(0,min(100,int(round(percent))))
    filled=round(width*pct/100)
    bar="█"*filled+"░"*(width-filled)
    return f"[{c_text(bar,color)}] {pct}%"


def print_step_progress(title,current_step,total_steps,detail="",*,done=False):
    pct=100 if done or total_steps<=0 else max(0,min(100,int(round(current_step*100/total_steps))))
    color="green" if pct>=100 else "cyan"
    tag=c_text("[100%]" if pct>=100 else f"[{pct:3d}%]",color)
    suffix=f" · {detail}" if detail else ""
    print(f"{tag} {title} {progress_bar(pct,16,color)} ({min(current_step,total_steps)}/{total_steps}){suffix}",flush=True)


class DeployProgress:
    """Unified, real-data-only ANSI progress tracker for smart deploy and resume."""
    def __init__(self,state):
        self.started=time.monotonic()
        self.tasks=[]
        self.status={}
        self.detail={}
        self.pct={}
        self.wait_info=None
        self.rebuild(state)

    def rebuild(self,state):
        task=state.get("wizard") or {}
        items=[]
        if state.get("zone"):
            if task.get("auto_dns"):
                items.append(("dns_create","Cloudflare DNS 记录创建"))
            items.append(("dns_verify","权威与公共 DNS 校验"))
        items.append(("base_install","基础组件安装"))
        total_nodes=sum(count for _,count in task.get("modes",[]))
        if total_nodes:
            items.append(("direct_nodes",f"直连节点部署"))
        if task.get("tsubasa"):
            items.append(("tsubasa","第六项 Tsubasa · Hysteria2 弱网隧道"))
        if task.get("xray_subscription"):
            items.append(("xray","兼容订阅（v2rayNG/v2rayN）"))
        if task.get("admin"):
            items.append(("admin","S-UI HTTPS 后台"))
        if task.get("substore"):
            items.append(("substore","Sub-Store 核心服务"))
        if task.get("store_admin"):
            items.append(("store-admin","Sub-Store HTTPS 后台"))
        if task.get("aggregate"):
            items.append(("aggregate","正式聚合发布"))
            items.append(("aggregate-qr","聚合二维码工具"))
        if task.get("federation"):
            items.append(("federation","多 VPS 联合聚合登记"))
        for role in task.get("roles",[]):
            items.append((role,"Cloudflare CDN 回源" if role=="cdn" else "Named Tunnel 入口"))
        items.append(("bbr","BBR 与 fq 网络队列"))
        items.append(("fail2ban","SSH Fail2ban 防护"))
        items.append(("firewall","最终安全确认（严格防护）"))
        self.tasks=items
        finished=set(task.get("finished") or [])
        reasons=task.get("reasons") or {}
        for key,_ in items:
            if key not in self.status:
                if key in finished:
                    self.status[key]="done"
                    self.pct[key]=100
                elif key in reasons:
                    self.status[key]="pending"
                    self.detail[key]=reasons[key]
                    self.pct[key]=0
                else:
                    self.status[key]="todo"
                    self.pct[key]=0
        if total_nodes:
            try:
                if STATE.is_file():
                    cur=current()
                    done_nodes=total_nodes-len(list(missing_plan(cur,task.get("modes",[]))))
                    self.set_nodes(done_nodes,total_nodes)
            except (Stop,OSError):
                pass

    def set_nodes(self,done_nodes,total_nodes):
        if total_nodes<=0:
            return
        pct=int(round(done_nodes*100/total_nodes))
        self.detail["direct_nodes"]=f"{done_nodes}/{total_nodes}"
        self.pct["direct_nodes"]=pct
        if done_nodes>=total_nodes:
            self.status["direct_nodes"]="done"
        elif done_nodes>0:
            self.status["direct_nodes"]="running"

    def set(self,key,state_name,*,percent=None,detail=""):
        if key not in self.status:
            return
        self.status[key]=state_name
        if detail:
            self.detail[key]=detail
        elif state_name in ("done","running","waiting"):
            self.detail.pop(key,None)
        if state_name=="done":
            self.pct[key]=100
        elif percent is not None:
            self.pct[key]=max(0,min(99,int(round(percent))))

    def overall_percent(self):
        if not self.tasks:
            return 0
        total=len(self.tasks)
        score=0.0
        all_done=True
        for key,_ in self.tasks:
            st=self.status.get(key,"todo")
            if st=="done":
                score+=1.0
            else:
                all_done=False
                score+=max(0,min(99,self.pct.get(key,0)))/100.0
        pct=int(round(score*100/total))
        if not all_done:
            return min(99,pct)
        return 100

    def render(self,*,wait=None,headline="ViaZen V2.0.2 Ultimate · 智能部署",running_note=True):
        self.wait_info=wait
        overall=self.overall_percent()
        elapsed_total=fmt_duration(time.monotonic()-self.started)
        bar_color="green" if overall==100 else "yellow" if self.wait_info else "cyan"
        lines=[
            "",
            c_text(headline,"bold"),
            f"总体部署进度 {progress_bar(overall,20,bar_color)} · 累计耗时：{elapsed_total}",
            "",
        ]
        for key,label in self.tasks:
            st=self.status.get(key,"todo")
            extra=self.detail.get(key,"")
            suffix=f" {extra}" if extra else ""
            if st=="done":
                lines.append(f"{c_text('[100%]','green')} {label}{suffix}")
            elif st=="running":
                p=self.pct.get(key,0)
                lines.append(f"{c_text(f'[执行中 {p:2d}%]','cyan')} {label}{suffix}")
            elif st=="waiting":
                lines.append(f"{c_text('[等待中]','yellow')} {label}{suffix}")
            elif st=="pending":
                lines.append(f"{c_text('[待处理]','yellow')} {label}{suffix}")
            elif st=="failed":
                lines.append(f"{c_text('[失败]','red')} {label}{suffix}")
            else:
                lines.append(f"{c_text('[待执行]','dim')} {label}")
        if self.wait_info:
            w=self.wait_info
            lines.append("")
            if "step_pct" in w:
                lines.append(f"当前步骤进度 {progress_bar(w['step_pct'],20,'cyan')}")
            if "neg_pct" in w:
                lines.append(f"否定缓存进度 {progress_bar(w['neg_pct'],20,'yellow')}")
            if "budget_pct" in w:
                bcolor="red" if w.get("timed_out") else "yellow"
                lines.append(f"当前等待预算 {progress_bar(w['budget_pct'],20,bcolor)}")
            if w.get("domain"):
                lines.append(f"当前域名：{w['domain']}")
            if w.get("task"):
                lines.append(f"当前任务：{w['task']}")
            if w.get("elapsed") is not None:
                lines.append(f"已等待：{fmt_duration(w['elapsed'])}")
            if w.get("remaining") is not None:
                lines.append(f"剩余等待预算：{fmt_duration(w['remaining'])}")
            if w.get("next_check") is not None:
                lines.append(f"下次复查：{max(0,int(round(w['next_check'])))}秒")
        if running_note and overall<100:
            lines.extend(["",c_text("程序正常运行，无需人工干预。","dim")])
        print("\n".join(lines),flush=True)


PROGRESS=None


def as_sui(*args, **kw):
    # Official S-UI puts its intermediate backup next to argv[0]. Keep the actual binary root-owned.
    command=[BIN,*args]
    if args[0]=="backup":
        command=["bash","-c",'exec -a "$1" "$2" "${@:3}"',"viazen",DB/"sui",BIN,*args]
    return operation(["runuser", "-u", ACCOUNT, "--", "env", f"SUI_DB_FOLDER={DB}", *command], **kw)


def sui_versions(binary=None):
    report=output([binary,"-v"],name="检查官方面板版本") if binary else as_sui("-v",name="检查官方面板版本").stdout.decode("utf-8","replace")
    versions=re.search(r"(?m)^S-UI Panel[ \t]+([0-9.]+)[ \t]*\r?\nSing-Box[ \t]+v([0-9.]+)[ \t]*$",report)
    if not versions:
        raise Stop("无法识别官方面板及核心版本。")
    return versions.groups()


def verify_sui_version():
    if sui_versions()!=(SUI_VERSION,CORE_VERSION):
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


def process_start(pid):
    try:
        return Path(f"/proc/{int(pid)}/stat").read_text().rsplit(")",1)[1].split()[19]
    except (OSError,ValueError,IndexError,TypeError):
        return None


@contextlib.contextmanager
def shell_lock(operation_name="ViaZen 维护"):
    require_root()
    with LOCK_FILE.open("a+",encoding="utf-8") as stream:
        deadline=time.monotonic()+8.0
        while True:
            try:
                fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                details=""
                bg_sync=False
                try:
                    stream.seek(0)
                    holder=json.loads(stream.read(1024))
                    start=process_start(holder["pid"])
                    if start and start==holder["start"]:
                        bg_sync=(holder.get("operation")=="联合来源自动刷新" and operation_name!="联合来源自动刷新")
                        details=f" {holder['operation']}，PID {holder['pid']}，终端 {holder['tty']}，取得锁 {holder['acquired']}。"
                except (ValueError,KeyError,TypeError,OSError):
                    pass
                if bg_sync and time.monotonic()<deadline:
                    time.sleep(.25)
                    continue
                raise Stop("已有 ViaZen 操作在运行。"+details+
                           "请等待任务结束，或回到原终端按 Ctrl+C 取消等待中的操作。请勿删除锁文件。") from None
        if TRIAL_STATE.is_file():
            if active("viazen-guard-rescue.timer") or active("viazen-guard-rescue.service"):
                raise Stop("严格防护试用的独立回退仍在等待或执行。回退结束前暂缓其他维护写入。")
        terminal=os.ttyname(0) if sys.stdin.isatty() else "无交互终端"
        record={"pid":os.getpid(),"start":process_start(os.getpid()),"tty":terminal,
                "operation":operation_name,"acquired":time.strftime("%Y-%m-%d %H:%M:%S %z")}
        stream.seek(0)
        stream.truncate()
        json.dump(record,stream,ensure_ascii=False)
        stream.flush()
        yield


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


def menu_choice(message,options,default=None):
    valid={str(option) for option in options}
    while True:
        value=ask(message,default)
        if value.isascii() and value.isdigit() and (choice:=value.lstrip("0") or "0") in valid:
            return choice
        print("请选择当前菜单显示的编号。")


def host(value):
    value=value.strip()
    if "://" in value or "/" in value or ":" in value:
        try:
            url=urllib.parse.urlsplit(value if "://" in value else "https://"+value)
            if (url.scheme!="https" or url.username is not None or url.password is not None
                    or url.path not in ("","/") or url.query or url.fragment or not url.hostname):
                raise ValueError
            if url.port not in (None,443):
                raise Stop("此处只填域名。非 443 端口请在端口字段填写；Reality 目标当前使用 443。")
            value=url.hostname
        except ValueError:
            raise Stop("请输入域名或不含凭据、路径和查询的 HTTPS 地址。") from None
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


def sha256_stream(stream):
    """Bounded incremental digest; works on native Python 3.10 too."""
    h=hashlib.sha256()
    for chunk in iter(lambda:stream.read(256*1024),b''):h.update(chunk)
    return h


OS_PLATFORMS={('debian', '12'): (3, 11), ('debian', '13'): (3, 11), ('ubuntu', '24.04'): (3, 11), ('ubuntu', '26.04'): (3, 11)}
def platform_check():
    info = os_info()
    release = (info.get("ID", "").strip('"'), info.get("VERSION_ID", "").strip('"'))
    if release not in OS_PLATFORMS or platform.machine() != "x86_64":
        raise Stop("安装目标为 Debian 12/13 或 Ubuntu 24.04/26.04 LTS 的 x86_64 系统。")
    if not Path("/run/systemd/system").is_dir() or sys.version_info < OS_PLATFORMS[release]:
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


def deployment_stage(state):
    phase=state.get("phase","未登记")
    if phase=="就绪":
        return "部分部署完成，向导仍有待完成任务" if state.get("wizard") else "本机部署就绪"
    return phase


def status():
    print("系统", os_info().get("PRETTY_NAME", platform.system()).strip('"'), platform.machine())
    print("内核", platform.release(), "CPU", os.cpu_count())
    if not Path("/run/systemd/system").is_dir():
        return
    print("S-UI", "运行中" if active("s-ui.service") else "未运行")
    print("ViaZen 防护", "运行中" if active("viazen-guard.service") else "未运行")
    if STATE.exists() and os.geteuid() == 0:
        state = current()
        print("部署阶段",deployment_stage(state),"订阅入口","已开放本机防火墙" if state.get("public") else "仅限本机")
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


def valid_ip(value,version=4):
    family=f"IPv{version}"
    try:
        result=ipaddress.ip_address(value)
        if result.version!=version or getattr(result,"scope_id",None):
            raise ValueError
    except ValueError as exc:
        raise Stop(f"请输入有效的公网 {family}。") from exc
    if (not result.is_global or result.is_multicast or result.is_reserved or
            version==6 and result not in ipaddress.ip_network("2000::/3")):
        raise Stop(f"此模式需要公网 {family}，局域网或保留地址不可作为正式入口。")
    return str(result)


def public_ipv6_candidates():
    if not socket.has_ipv6 or not shutil.which("ip"):
        return []
    try:
        interfaces=json.loads(output(["ip","-j","-6","address","show","scope","global"]))
    except (Stop,ValueError):
        return []
    addresses=[]
    for interface in interfaces:
        if "UP" not in interface.get("flags",[]):
            continue
        for item in interface.get("addr_info",[]):
            if any(item.get(flag) for flag in ("tentative","dadfailed","deprecated","temporary")):
                continue
            try:
                value=valid_ip(item.get("local"),6)
            except Stop:
                continue
            if value not in addresses:
                addresses.append(value)
    return addresses


def selected_addresses(state):
    return (state["address"],state["address6"]) if state.get("address6") else (state["address"],)


def ipv6_enabled(state):
    return bool(state.get("address6") or ":" in state.get("address",""))


def state_ipv6(state):
    if not state:
        return ""
    raw=state.get("address6") or (state.get("address","") if ":" in state.get("address","") else "")
    obj=ip_identity(raw)
    return obj.compressed if obj and obj.version==6 else ""


def ipv4_enabled(state):
    if not state:
        return False
    obj=ip_identity(state.get("address",""))
    return bool(obj and obj.version==4)


def verify_ipv6_plan(state):
    if ipv6_enabled(state) and (state.get("address6") or state["address"]) not in public_ipv6_candidates():
        raise PrerequisitePending("保存计划中的 IPv6 地址尚未在本机就绪。恢复该地址后可继续原计划。")


def direct_listen(state):
    return "::" if ipv6_enabled(state) else "0.0.0.0"


def plan_addresses(zone):
    found=public_ipv6_candidates()
    choice="1"
    if found:
        prompt="地址族：1 IPv4；2 仅 IPv6"+("；3 双栈（A 和 AAAA）" if zone else "")
        choice=menu_choice(prompt,(1,2,3) if zone else (1,2),1)
    if choice=="1":
        return {"address":valid_ip(ask("公网 IPv4",public_ipv4() or None))}
    address6=valid_ip(ask("公网 IPv6（须已配置到本机）",found[0]),6)
    if address6 not in found:
        raise Stop("所选 IPv6 未在本机就绪。请检查接口，或重新选择 IPv4。")
    if choice=="2":
        return {"address":address6}
    return {"address":valid_ip(ask("公网 IPv4",public_ipv4() or None)),"address6":address6}


def dns_addresses(domain):
    try:
        result=subprocess.run(["getent","ahosts",domain],capture_output=True,text=True,timeout=4)
        return {str(ipaddress.ip_address(row.split()[0])) for row in result.stdout.splitlines() if row.strip()}
    except (OSError,subprocess.TimeoutExpired,ValueError):
        return set()


PUBLIC_DNS_RESOLVERS=("https://cloudflare-dns.com/dns-query","https://dns.google/resolve")
SMART_DNS=None


def verify_dns_match(domain,matches,requirement,*,wait,expected=None):
    if SMART_DNS is not None and domain in SMART_DNS.records:
        return SMART_DNS.require(domain,matches,expected)
    delays=(0,1,2,4,8) if wait else (0,)
    for index,delay in enumerate(delays):
        if delay:
            time.sleep(delay)
        local=dns_addresses(domain)
        if matches(local):
            print(domain,"本机 DNS 匹配。",requirement)
            return local
        if index in (0,len(delays)-1):
            answers=[]
            details=[]
            for label,resolver in zip(("Cloudflare","Google"),PUBLIC_DNS_RESOLVERS):
                try:
                    answer=public_dns_addresses(resolver,domain)
                except Stop as exc:
                    details.append(f"{label}：{exc}")
                except (OSError,ValueError,KeyError,TypeError,AttributeError):
                    details.append(f"{label}：查询超时、连接失败或响应异常")
                else:
                    answers.append(answer)
                    details.append(f"{label}：{'匹配' if matches(answer) else '地址未匹配'}")
            if len(answers)==len(PUBLIC_DNS_RESOLVERS) and all(matches(answer) for answer in answers):
                print(domain,"本机 DNS 暂未匹配，两个公共递归器均验证通过。客户端网络及证书继续独立检查。")
                return set.union(*answers)
        if wait and index==0:
            print(domain,"等待 DNS 匹配后复查。",flush=True)
    observed="、".join(sorted(local)) or "无地址"
    raise PrerequisitePending(f"{domain} 本机 DNS：{observed}；{'；'.join(details)}。"
                              f"{requirement} 请核对权威记录，随后从菜单 01 续接。")


def verify_direct_dns(domain,address,*,wait=False):
    expected={address} if isinstance(address,str) else set(address)
    expected_label="、".join(sorted(expected))
    return verify_dns_match(domain,lambda result: result==expected,
                            f"灰云记录要求只解析到 {expected_label}。",wait=wait,expected=expected)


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
        return {"host":state["domain"],"listen":direct_listen(state)}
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
        if foreign_nft_policy(objects,owned):
            managed.append("现有 nftables 规则")
    if managed:
        raise Stop("检测到已有防火墙：" + "、".join(managed) + "。初装需使用已核对的独立环境，原有规则继续由管理员管理。")


def foreign_nft_policy(objects,owned):
    for entry in objects:
        for kind,item in entry.items():
            if kind in ("metainfo","table") or item.get("table") in owned:
                continue
            if kind=="chain" and "hook" not in item:
                continue
            if kind=="chain" and item.get("type")=="filter" and item.get("policy")=="accept":
                continue
            return True
    return False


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


def trusted_system_dns_resolvers(resolv_path=None, *, max_resolvers=8):
    """Parse trusted system DNS resolver IPs from /etc/resolv.conf without opening private networks broadly."""
    target = Path("/etc/resolv.conf") if resolv_path is None else Path(resolv_path)
    try:
        resolved = target.resolve(strict=True)
        if not resolved.is_file():
            return ()
        if resolv_path is None and hasattr(os, "getuid"):
            st = resolved.stat()
            allowed_uids = {0}
            for sys_user in ("systemd-resolve", "_systemd-resolve"):
                try:
                    allowed_uids.add(pwd.getpwnam(sys_user).pw_uid)
                except KeyError:
                    pass
            if st.st_uid not in allowed_uids or (st.st_mode & 0o022):
                return ()
        raw = resolved.read_text(encoding="utf-8", errors="ignore")
    except OSError:
        return ()
    found = []
    seen = set()
    for line in raw.splitlines():
        clean = line.split("#", 1)[0].split(";", 1)[0].strip()
        if not clean:
            continue
        parts = clean.split()
        if len(parts) < 2 or parts[0].lower() != "nameserver":
            continue
        candidate = parts[1].split("%", 1)[0].strip()
        try:
            addr = ipaddress.ip_address(candidate)
        except ValueError:
            continue
        if addr.is_unspecified or addr.is_multicast:
            continue
        canonical = str(addr)
        if canonical not in seen:
            seen.add(canonical)
            found.append(addr)
            if len(found) >= max_resolvers:
                break
    return tuple(found)


def egress_dns_rules(uid, *, resolvers=None):
    """Build minimal per-UID TCP/UDP 53 egress accept rules for loopback and BOUNDARY system DNS resolvers."""
    if resolvers is None:
        resolvers = trusted_system_dns_resolvers()
    boundary_nets = tuple(ipaddress.ip_network(item) for item in BOUNDARY)
    lines = [
        f'meta skuid {uid} oifname "lo" ip daddr 127.0.0.53 udp dport 53 accept',
        f'meta skuid {uid} oifname "lo" ip daddr 127.0.0.53 tcp dport 53 accept',
    ]
    seen_loopback = {"127.0.0.53"}
    seen_boundary = set()
    for item in resolvers:
        addr = item if isinstance(item, (ipaddress.IPv4Address, ipaddress.IPv6Address)) else ipaddress.ip_address(str(item))
        if addr.is_unspecified or addr.is_multicast:
            continue
        family = "ip" if addr.version == 4 else "ip6"
        canonical = str(addr)
        if addr.is_loopback:
            if canonical not in seen_loopback:
                seen_loopback.add(canonical)
                lines.append(f'meta skuid {uid} oifname "lo" {family} daddr {canonical} udp dport 53 accept')
                lines.append(f'meta skuid {uid} oifname "lo" {family} daddr {canonical} tcp dport 53 accept')
        elif any(addr.version == net.version and addr in net for net in boundary_nets):
            if canonical not in seen_boundary:
                seen_boundary.add(canonical)
                lines.append(f'meta skuid {uid} {family} daddr {canonical} udp dport 53 accept')
                lines.append(f'meta skuid {uid} {family} daddr {canonical} tcp dport 53 accept')
    return lines


def nat_ipv4_allowed_ports(state):
    """Return explicitly authorized NAT IPv4 mapped inbound ports {'tcp': set, 'udp': set}."""
    cfg = state.get("nat_ipv4")
    if not isinstance(cfg, dict) or not cfg.get("enabled"):
        return {"tcp": set(), "udp": set()}
    result = {"tcp": set(), "udp": set()}
    for proto in ("tcp", "udp"):
        for item in (cfg.get(proto) or ()):
            if isinstance(item, int) and not isinstance(item, bool) and 1 <= item <= 65535:
                result[proto].add(item)
    return result


def set_nat_ipv4_compat(state, *, enabled, tcp_ports=(), udp_ports=()):
    """Return a copy of state with explicit NAT IPv4 inbound compat configuration applied."""
    updated = json.loads(json.dumps(state))
    if not enabled:
        updated.pop("nat_ipv4", None)
        return updated
    if not (ipv6_enabled(updated) and not updated.get("address6")):
        raise Stop("仅主地址为 IPv6 且未配置公网 IPv4（NAT IPv4 映射环境）时需要启用 NAT IPv4 入站兼容。")
    clean_tcp = sorted({int(p) for p in tcp_ports if isinstance(p, int) and not isinstance(p, bool) and 1 <= p <= 65535})
    clean_udp = sorted({int(p) for p in udp_ports if isinstance(p, int) and not isinstance(p, bool) and 1 <= p <= 65535})
    if not clean_tcp and not clean_udp:
        raise Stop("启用 NAT IPv4 入站兼容至少须明确授权一个 TCP 或 UDP 映射端口。")
    updated["nat_ipv4"] = {"enabled": True, "tcp": clean_tcp, "udp": clean_udp}
    return updated


def make_guard(state, *, dns_resolvers=None):
    uid = pwd.getpwnam(ACCOUNT).pw_uid
    native=bool(state.get("native_admin") and not state.get("admin_locked") and state.get("phase")!="恢复待验证")
    port_set = [] if native else [state["panel_port"]]
    if not state.get("public"):
        port_set.append(state["sub_port"])
    port_set.extend(state.get("staged", []))
    guarded = "\n    ".join(f'iifname != "lo" {proto} dport {{ {", ".join(map(str,sorted(set(values))))} }} drop'
                            for proto,values in (("tcp",port_set),("udp",[*port_set,state["panel_port"]])) if values)
    private4 = ", ".join(item for item in BOUNDARY if ":" not in item)
    private6 = ", ".join(item for item in BOUNDARY if ":" in item)
    scope = []
    if native:
        # Upstream trusts proxy headers from private peers. Public direct mode
        # admits global IPv4 sources and reserves loopback for local maintenance.
        scope.append(f'iifname != "lo" ip saddr {{ {private4} }} tcp dport {state["panel_port"]} drop')
        rejected=f'ip6 saddr {{ {private6} }}' if ipv6_enabled(state) else 'meta nfproto ipv6'
        scope.append(f'iifname != "lo" {rejected} tcp dport {state["panel_port"]} drop')
    port_rules=state.get("port_rules",{})
    admin_ipv6=False
    if admin:=state.get("store_admin"):
        admin_ipv6=bool(admin.get("ipv6")) and ipv6_enabled(state) and not admin.get("network")
        if admin.get("network"):
            scope.append(f'iifname != "lo" ip saddr != {admin["network"]} tcp dport {admin["port"]} drop')
            scope.append(f'iifname != "lo" meta nfproto ipv6 tcp dport {admin["port"]} drop')
        elif admin_ipv6:
            scope.append(f'iifname != "lo" ip6 saddr {{ {private6} }} tcp dport {admin["port"]} drop')
        else:
            scope.append(f'iifname != "lo" meta nfproto ipv6 tcp dport {admin["port"]} drop')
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
    if ipv6_enabled(state):
        allowed6=valid_ip(state.get("address6") or state["address"],6)
        direct={"tcp":set(),"udp":set()}
        if state.get("public") and not state.get("subscription_nets"):
            direct["tcp"].add(state["sub_port"])
        if native:
            direct["tcp"].add(state["panel_port"])
        if admin_ipv6 and (admin:=state.get("store_admin")):
            direct["tcp"].add(admin["port"])
        if alias:=state.get("subscription_alias"):
            direct["tcp"].add(alias["port"])
        for node in edge_nodes:
            if node["role"] in ("direct","domain"):
                for proto in direct:
                    if node["transport"] in ("both",proto):
                        direct[proto].add(node["port"])
        nat_v4=nat_ipv4_allowed_ports(state)
        for proto,ports in direct.items():
            if ports:
                numbers=", ".join(map(str,sorted(ports)))
                scope.append(f'iifname != "lo" ip6 daddr != {allowed6} {proto} dport {{ {numbers} }} drop')
                if not state.get("address6"):
                    v4_drop=sorted(ports - nat_v4[proto])
                    if v4_drop:
                        drop_nums=", ".join(map(str,v4_drop))
                        scope.append(f'iifname != "lo" meta nfproto ipv4 {proto} dport {{ {drop_nums} }} drop')
    fed_nat=state.get("fed_nat")
    if fed_nat is not None:
        if not fed_nat_cfg_valid(fed_nat):
            raise Stop("NAT 联邦状态异常，拒绝刷新防火墙。")
        nat_port=fed_nat["port"]
        scope.append(f'iifname != "lo" meta nfproto ipv6 tcp dport {nat_port} drop')
        scope.append(f'iifname != "lo" udp dport {nat_port} drop')
        if nat_port not in nat_ipv4_allowed_ports(state)["tcp"]:
            scope.append(f'iifname != "lo" meta nfproto ipv4 tcp dport {nat_port} drop')
    strict=state.get("strict_firewall")
    if strict:
        opens={"tcp":set(strict["ssh"]+strict["extra_tcp"]),"udp":set()}
        if ts:=state.get("tsubasa"):
            opens["udp"].add(port(str(ts["port"])))
        if state.get("public"):
            opens["tcp"].add(state["sub_port"])
        if native:
            opens["tcp"].add(state["panel_port"])
        if state.get("store_admin"):
            opens["tcp"].add(state["store_admin"]["port"])
        if alias:=state.get("subscription_alias"):
            opens["tcp"].add(alias["port"])
        for node in state.get("access",{}).values():
            if node["role"]=="tunnel":
                continue
            for proto in opens:
                if node["transport"] in (proto,"both"):
                    opens[proto].add(node["port"])
        if fed_nat and fed_nat["port"] in nat_ipv4_allowed_ports(state)["tcp"]:
            opens["tcp"].add(fed_nat["port"])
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
    dns_allow="\n    ".join(egress_dns_rules(uid, resolvers=dns_resolvers))
    return bp_guard_embed(f"""add table inet viazen_guard
delete table inet viazen_guard
table inet viazen_guard {{
  chain input {{
    type filter hook input priority -20; policy accept;
    {guarded}
    {scoped}
  }}
  chain egress {{
    type filter hook output priority -20; policy accept;
    {admin_gate}
    meta skuid {uid} ct state established,related accept
    {dns_allow}
    meta skuid {uid} fib daddr type local drop
    meta skuid {uid} ip daddr {{ {private4} }} drop
    meta skuid {uid} ip6 daddr {{ {private6} }} drop
  }}
}}
""")


def make_substore_guard(uid, *, dns_resolvers=None, extra_egress="", bridge_chain=""):
    a4=", ".join(item for item in BOUNDARY if ":" not in item)
    a6=", ".join(item for item in BOUNDARY if ":" in item)
    dns_allow="\n    ".join(egress_dns_rules(uid, resolvers=dns_resolvers))
    extra_block=(extra_egress.rstrip("\n") + "\n") if extra_egress.strip() else ""
    bridge_block=(bridge_chain.rstrip("\n") + "\n") if bridge_chain.strip() else ""
    return f"""add table inet viazen_substore
delete table inet viazen_substore
table inet viazen_substore {{
{bridge_block}  chain egress {{
    type filter hook output priority -20; policy accept;
    meta skuid {uid} ct state established,related accept
    {dns_allow}
{extra_block}    meta skuid {uid} fib daddr type local drop
    meta skuid {uid} ip daddr {{ {a4} }} drop
    meta skuid {uid} ip6 daddr {{ {a6} }} drop
  }}
}}
"""


def _snapshot_nft_state(disk_path, table_name):
    """Capture persisted disk nft file and live kernel inet table separately before mutation."""
    disk_bytes = None
    if disk_path.is_file() and not disk_path.is_symlink():
        disk_bytes = disk_path.read_bytes()
    had_live = False
    live_script = None
    proc = operation(["nft", "list", "table", "inet", table_name], name=f"快照内核防火墙表 {table_name}", check=False)
    if proc is not None and getattr(proc, "returncode", 1) == 0:
        out = getattr(proc, "stdout", b"") or b""
        if isinstance(out, str):
            out = out.encode("utf-8")
        if out.strip():
            had_live = True
            header = f"add table inet {table_name}\ndelete table inet {table_name}\n".encode("utf-8")
            live_script = header + out + (b"" if out.endswith(b"\n") else b"\n")
    return {
        "table": table_name,
        "disk_path": str(disk_path),
        "disk_bytes": disk_bytes,
        "had_live": had_live,
        "live_script": live_script,
    }


def _persist_rollback_failure_record(table_name, disk_path, snap, errors, *, context="回滚"):
    """Persist unrecoverable rollback artifacts and emit an unmistakable stderr alarm."""
    stamp = time.strftime("%Y%m%d-%H%M%S") + "-" + secrets.token_hex(3)
    rec_dir = BASE / "backups" / f"rollback-recovery-{table_name}-{stamp}"
    saved_paths = {}
    try:
        rec_dir.mkdir(parents=True, mode=0o700, exist_ok=True)
        if snap.get("disk_bytes") is not None:
            dp = rec_dir / f"{disk_path.name}.orig"
            atomic(dp, snap["disk_bytes"], 0o600)
            saved_paths["disk_snapshot"] = str(dp)
        if snap.get("live_script") is not None:
            lp = rec_dir / f"{table_name}.live.nft"
            atomic(lp, snap["live_script"], 0o600)
            saved_paths["live_snapshot"] = str(lp)
        manifest = {
            "timestamp": stamp,
            "context": context,
            "table": table_name,
            "disk_path": str(disk_path),
            "had_live": bool(snap.get("had_live")),
            "errors": list(errors),
            "snapshots": saved_paths,
        }
        mp = rec_dir / "recovery.json"
        atomic(mp, json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", 0o600)
        saved_paths["manifest"] = str(mp)
    except OSError as exc:
        saved_paths["record_error"] = str(exc)
    detail = "；".join(errors)
    where = saved_paths.get("manifest") or str(rec_dir)
    print(f"[严重告警] {context}回滚 {table_name} 失败：{detail}。恢复快照已保留于：{where}", file=sys.stderr)
    return where


def _rollback_nft_state(disk_path, table_name, snap, *, restore_disk=True, restore_live=True, context="回滚"):
    """Separately restore persisted disk file and live kernel nftables rules; alarm loudly on any failure."""
    if not snap:
        return
    errors = []
    if restore_disk and snap.get("disk_bytes") is not None:
        try:
            atomic(disk_path, snap["disk_bytes"])
        except (Stop, OSError) as exc:
            errors.append(f"磁盘持久化规则 {disk_path} 恢复失败：{exc}")
    if restore_live:
        try:
            if snap.get("had_live") and snap.get("live_script"):
                with tempfile.TemporaryDirectory(dir=BASE) as temp:
                    live_file = Path(temp) / f"rollback-{table_name}.nft"
                    atomic(live_file, snap["live_script"])
                    proc = operation(["nft", "-f", live_file], name=f"恢复内核防火墙表 {table_name}", check=False)
                    if proc is not None and getattr(proc, "returncode", 0) != 0:
                        raise Stop(f"nft -f 返回码 {proc.returncode}")
            elif not snap.get("had_live"):
                if snap.get("disk_bytes") is not None and restore_disk:
                    # Fallback if pre-snapshot had no live output (e.g. mocked/minimal env) but disk file existed
                    proc = operation(["nft", "-f", disk_path], name=f"按原持久化文件恢复内核表 {table_name}", check=False)
                    if proc is not None and getattr(proc, "returncode", 0) != 0:
                        raise Stop(f"nft -f 返回码 {proc.returncode}")
                else:
                    proc = operation(["nft", "delete", "table", "inet", table_name], name=f"清理未曾存在的内核表 {table_name}", check=False)
                    if proc is not None and getattr(proc, "returncode", 0) != 0:
                        raise Stop(f"nft delete 返回码 {proc.returncode}")
        except (Stop, OSError) as exc:
            errors.append(f"内核运行时表 inet {table_name} 恢复失败：{exc}")
    if errors:
        where = _persist_rollback_failure_record(table_name, disk_path, snap, errors, context=context)
        raise Stop(f"[严重告警] {context}期间防火墙 {table_name} 回滚未完成（{'；'.join(errors)}），恢复记录已保留于 {where}。")


def refresh_substore_guard(*, dns_resolvers=None):
    rules=BASE/"substore.nft"
    if not rules.is_file() or rules.is_symlink():
        return False
    uid=pwd.getpwnam(SUBACCOUNT).pw_uid
    existing=rules.read_text(encoding="utf-8")
    bridge_chain=""
    m_bridge=re.search(r"(  chain bridge_route \{\n.*?\n  \}\n)",existing,re.DOTALL)
    if m_bridge:
        bridge_chain=m_bridge.group(1)
    extra_lines=[]
    for line in existing.splitlines():
        stripped=line.strip()
        if not stripped.startswith(f"meta skuid {uid} "):
            continue
        if stripped.endswith(" dport 53 accept"):
            continue
        if ("oifname \"lo\"" in stripped and "tcp dport " in stripped and stripped.endswith(" accept")) or (
                "ct status dnat " in stripped and stripped.endswith(" accept")):
            extra_lines.append("    "+stripped)
    rendered=make_substore_guard(uid, dns_resolvers=dns_resolvers,
                                 extra_egress="\n".join(extra_lines), bridge_chain=bridge_chain)
    if rendered==existing:
        return False
    snap=_snapshot_nft_state(rules, "viazen_substore")
    live_applied=False
    disk_written=False
    try:
        with tempfile.TemporaryDirectory(dir=BASE) as temp:
            candidate=Path(temp)/"substore.nft"
            atomic(candidate,rendered)
            operation(["nft","--check","-f",candidate],name="Sub-Store 防护规则语法检查")
            operation(["nft","-f",candidate],name="应用 Sub-Store 出口保护")
            live_applied=True
            atomic(rules,rendered)
            disk_written=True
        operation(["nft","list","table","inet","viazen_substore"],name="复查聚合服务出口保护")
    except (Stop,OSError,ValueError,KeyboardInterrupt):
        if live_applied or disk_written:
            _rollback_nft_state(rules, "viazen_substore", snap,
                                restore_disk=disk_written, restore_live=live_applied,
                                context="Sub-Store 防火墙刷新")
        raise
    return True


def service_account_egress_check(user=ACCOUNT, *, host="www.gstatic.com", url="https://www.gstatic.com/generate_204", timeout=6):
    """Run real DNS resolution + HTTPS 204 probe as the unprivileged service user (e.g. viazen-sui)."""
    probe_code=(
        "import json,socket,time,urllib.request\n"
        f"host={host!r}; url={url!r}; to={float(timeout)!r}\n"
        "res={'dns_ok':False,'addrs':[],'https_ok':False,'status':None,'ms':None,'error':''}\n"
        "t0=time.monotonic()\n"
        "try:\n"
        " infos=socket.getaddrinfo(host,443,type=socket.SOCK_STREAM)\n"
        " res['addrs']=sorted({i[4][0] for i in infos})\n"
        " res['dns_ok']=bool(res['addrs'])\n"
        " opener=urllib.request.build_opener(urllib.request.ProxyHandler({}))\n"
        " with opener.open(urllib.request.Request(url,headers={'User-Agent':'ViaZen-Check/2.0'}),timeout=to) as r:\n"
        "  res['status']=r.status\n"
        "  res['https_ok']=200<=r.status<400\n"
        " res['ms']=int((time.monotonic()-t0)*1000)\n"
        "except Exception as exc:\n"
        " res['error']=f'{type(exc).__name__}: {exc}'\n"
        "print(json.dumps(res))\n"
    )
    py=shutil.which("python3") or sys.executable
    if shutil.which("runuser"):
        cmd=["runuser","-u",user,"--",py,"-c",probe_code]
    elif shutil.which("su"):
        cmd=["su","-s",py,user,"-c",probe_code]
    else:
        return {"dns_ok":False,"addrs":[],"https_ok":False,"status":None,"ms":None,"error":"missing runuser/su"}
    proc=operation(cmd,name=f"服务账号 {user} 出站连通性检查",check=False)
    text=(proc.stdout or b"").decode("utf-8",errors="replace").strip().splitlines()
    if text:
        try:
            return json.loads(text[-1])
        except ValueError:
            pass
    err=(proc.stderr or b"").decode("utf-8",errors="replace").strip()
    return {"dns_ok":False,"addrs":[],"https_ok":False,"status":None,"ms":None,"error":err or f"exit {proc.returncode}"}


def refresh_guard(state):
    rules = make_guard(state)
    snap = _snapshot_nft_state(GUARD, "viazen_guard")
    live_applied = False
    disk_written = False
    try:
        with tempfile.TemporaryDirectory(dir=BASE) as temp:
            candidate = Path(temp) / "rules.nft"
            atomic(candidate, rules)
            operation(["nft","--check","-f",candidate], name="防火墙规则语法检查")
            operation(["nft","-f",candidate], name="应用 ViaZen 独立防火墙")
            live_applied = True
            atomic(GUARD, rules)
            disk_written = True
        operation(["nft","list","table","inet","viazen_guard"], name="复查实际防火墙规则")
    except (Stop, OSError, ValueError, KeyboardInterrupt):
        if live_applied or disk_written:
            _rollback_nft_state(GUARD, "viazen_guard", snap,
                                restore_disk=disk_written, restore_live=live_applied,
                                context="viazen_guard 防火墙刷新")
        raise


class ReleaseRedirect(urllib.request.HTTPRedirectHandler):
    max_redirections=2
    max_repeats=1

    def redirect_request(self,req,fp,code,msg,headers,newurl):
        target=urllib.parse.urlsplit(newurl)
        if (urllib.parse.urlsplit(req.full_url).netloc!="github.com" or target.scheme!="https"
                or target.netloc not in ("release-assets.githubusercontent.com","objects.githubusercontent.com")):
            raise Stop("固定组件下载已拒绝非官方重定向。")
        return super().redirect_request(req,fp,code,msg,headers,newurl)


def cached_release(url,digest,cap):
    source=urllib.parse.urlsplit(url)
    name=source.path.rsplit("/",1)[-1]
    if (source.scheme!="https" or source.netloc not in ("github.com","nodejs.org")
            or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*",name)):
        raise Stop("固定组件来源无效。")
    folder=BASE/"component-cache"
    folder.mkdir(mode=0o700,parents=True,exist_ok=True)
    info=folder.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid!=0 or info.st_mode&0o077:
        raise Stop("固定组件缓存目录必须由 root 持有，权限为 0700。")
    path=folder/(digest+"-"+name)
    if path.exists() or path.is_symlink():
        info=path.lstat()
        if (stat.S_ISREG(info.st_mode) and info.st_uid==0 and not info.st_mode&0o077
                and 0<info.st_size<=cap and file_sha(path)==digest):
            print("[复用] 已核验的固定组件",name)
            return path
    opener=urllib.request.build_opener(ReleaseRedirect(),urllib.request.ProxyHandler({}))
    for attempt in range(2):
        temporary=None
        try:
            with tempfile.NamedTemporaryFile(dir=folder,prefix=".release-",delete=False) as dest:
                temporary=Path(dest.name)
                deadline=time.monotonic()+90
                hasher=hashlib.sha256()
                count=0
                with opener.open(url,timeout=12) as response:
                    cl_hdr=response.headers.get("Content-Length","")
                    total_bytes=int(cl_hdr) if cl_hdr.isdigit() and int(cl_hdr)>0 else 0
                    started_dl=time.monotonic()
                    last_draw=0.0
                    last_pct=-1
                    is_tty=ansi_enabled()
                    while chunk:=response.read1(min(256*1024,cap+1-count)):
                        count+=len(chunk)
                        if count>cap:
                            raise Stop("固定组件超过大小限制。")
                        if time.monotonic()>deadline:
                            raise TimeoutError("release deadline")
                        hasher.update(chunk)
                        dest.write(chunk)
                        now_dl=time.monotonic()
                        if total_bytes:
                            pct=min(99,int(count*100/total_bytes))
                            if (is_tty and now_dl-last_draw>=0.4) or (not is_tty and pct-last_pct>=25):
                                line=f"下载 {name} {progress_bar(pct,16,'cyan')} · {count/1048576:.1f}/{total_bytes/1048576:.1f} MiB · {fmt_duration(now_dl-started_dl)}"
                                print(("\r"+line) if is_tty else line,end="" if is_tty else "\n",flush=True)
                                last_draw,last_pct=now_dl,pct
                        elif now_dl-last_draw>=1.0:
                            line=f"下载 {name} 已接收 {count/1048576:.1f} MiB · {fmt_duration(now_dl-started_dl)}"
                            print(("\r"+line) if is_tty else line,end="" if is_tty else "\n",flush=True)
                            last_draw=now_dl
                    if is_tty and last_draw:
                        print("",flush=True)
                if not count or (total_bytes and count!=total_bytes) or hasher.hexdigest()!=digest:
                    raise Stop("固定组件 SHA-256 与发行记录不符。")
                dest.flush()
                os.fsync(dest.fileno())
            os.replace(temporary,path)
            print(c_text(f"[100%] 已下载并核验 {name}（{count/1048576:.1f} MiB）","green"),flush=True)
            return path
        except (OSError,http.client.HTTPException) as exc:
            if attempt or isinstance(exc,urllib.error.HTTPError) and exc.code<500:
                raise Stop("无法获取已核验的固定组件 "+name+"。") from exc
        finally:
            if temporary is not None:
                temporary.unlink(missing_ok=True)


def fetch_sui():
    return cached_release(SUI_URL,SUI_SHA256,180*1024**2)


def unpack_sui(archive,work,*,with_unit=False):
    files=[("sui",180*1024**2,0o755)]
    if with_unit:
        files.append(("s-ui.service",64*1024,0o644))
    try:
        with tarfile.open(archive,"r:gz") as bundle:
            for name,cap,mode in files:
                member=bundle.getmember("s-ui/"+name)
                if not member.isfile() or not 0<member.size<=cap:
                    raise Stop("S-UI 官方安装包结构异常。")
                atomic(work/name,bundle.extractfile(member).read(),mode)
    except (tarfile.TarError,KeyError) as exc:
        raise Stop("S-UI 官方安装包缺少预期文件或无法解包。") from exc
    candidate=work/"sui"
    if sui_versions(candidate)!=(SUI_VERSION,CORE_VERSION):
        raise Stop("下载的 S-UI 和内置核心版本不匹配。")
    return candidate


def require_fresh_install():
    if STATE.exists() or BIN.parent.exists() or SUI_UNIT.exists() or Path("/usr/bin/s-ui").exists():
        raise Stop("已有 S-UI 或 ViaZen 记录，请用继续部署或维护菜单。")
    try:
        pwd.getpwnam(ACCOUNT)
    except KeyError:
        pass
    else:
        raise Stop("发现同名服务账户，请确认其现有用途。")
    if DB.exists() or CERTS.exists() or GUARD_UNIT.exists() or SUI_OVERRIDE.exists():
        raise Stop("发现既有配置目录或系统服务，已停止。")


def install(options=None,*,restore_ports=None):
    mem, disk = platform_check()
    require_fresh_install()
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
    smart=options.get("wizard",{}).get("smart",False)
    if restore_ports:
        panel_port,sub_port=restore_ports
    elif smart:
        panel_port,sub_port=check_smart_ports(options)["listeners"]
    else:
        panel_port = port(ask("管理面板本机端口",2095))
        sub_port = port(ask("HTTPS 订阅端口",2096))
    if panel_port == sub_port or {panel_port, sub_port}.intersection(used_ports()):
        raise Stop("面板或订阅端口占用，请选择其他端口。")
    print(f"计划安装 S-UI {SUI_VERSION}，面板 {panel_port} 仅限本机。HTTPS 订阅 {sub_host(options)}:{sub_port} 校验后开放。")
    if not smart and not restore_ports and not confirm("确认安装官方面板"):
        raise Stop("已取消安装。")
    BASE.mkdir(mode=0o700, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=BASE) as tmp:
        work=Path(tmp)
        print_step_progress("基础组件安装",1,5,"资源与端口已核对，开始获取固定版 S-UI")
        candidate=unpack_sui(fetch_sui(),work,with_unit=True)
        print_step_progress("基础组件安装",2,5,"固定版 S-UI 已校验，开始检查 nftables")
        if not shutil.which("nft"):
            print("正通过系统软件源安装 nftables…",flush=True)
            operation(["apt-get","update"],live=True,timeout=300)
            operation(["apt-get","install","-y","--no-install-recommends","nftables"],live=True,timeout=300)
        firewall_conflict()
        print_step_progress("基础组件安装",3,5,"防火墙环境已核对，开始部署服务文件")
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
        atomic(BIN,candidate.read_bytes(),0o755)
        atomic(SUI_UNIT,(work/"s-ui.service").read_bytes(),0o644)
        atomic(BIN.parent / ".viazen", f"S-UI {SUI_VERSION}\n")
    print_step_progress("基础组件安装",4,5,"服务文件已部署，开始初始化数据库")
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
    print_step_progress("基础组件安装",5,5,"S-UI 与基础防护已启动",done=True)
    if not state.get("wizard"):
        panel_info(state)
    return state


def panel_info(state, *, guided=False, authorization=True):
    port_number=state["panel_port"]
    if state.get("native_admin"):
        print("官方 HTTPS 后台",panel_origin(state)+"/"+state["panel_path"]+"/")
        if authorization:
            print("从官方面板管理短期 API Token。")
        return
    print(f"在电脑新开终端，使用原 SSH 用户及服务器地址运行 ssh -NT -L {port_number}:127.0.0.1:{port_number} 用户@服务器")
    print(f"保持隧道运行，再用浏览器访问 http://127.0.0.1:{port_number}/{state['panel_path']}/")
    if not authorization:
        return
    print("登录官方面板后，在设置的 API Token 页面创建短期 Token。")
    if guided:
        print("本向导会在当前会话等待 Token，授权后直接继续证书和批量部署。")
    else:
        print("可从主菜单查看初始管理员，随后选择「继续部署 / 批量新增」。")


class PanelHTTPS(urllib.request.HTTPSHandler):
    def __init__(self,address):
        super().__init__(context=ssl.create_default_context())
        self.address=address

    def https_open(self,request):
        def connect(host,**options):
            conn=http.client.HTTPSConnection(host,**options)
            conn._create_connection=lambda destination,timeout,source: socket.create_connection((self.address,destination[1]),timeout,source)
            return conn
        return self.do_open(connect,request,context=self._context)


def panel_origin(state):
    host_name=state.get("native_admin",{}).get("host")
    scheme="https" if host_name else "http"
    return f"{scheme}://{url_host(host_name or '127.0.0.1')}:{state['panel_port']}"


def panel_opener(state,*,cookies=False,address=None):
    handlers=[urllib.request.ProxyHandler({}),NoRedirect()]
    if state.get("native_admin"):
        handlers.append(PanelHTTPS(address or "127.0.0.1"))
    if cookies:
        handlers.append(urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))
    return urllib.request.build_opener(*handlers)


def panel_error(route,status,message=None):
    # The upstream msg can echo arbitrary config, links or credentials. Only show known literal fragments.
    safe_errors=("invalid token","invalid login","unknown action","invalid character",
                 "UNIQUE constraint failed","record not found","database is locked",
                 "missing or invalid parameter","address already in use","permission denied")
    message=message if isinstance(message,str) else ""
    reason=next((item for item in safe_errors if item.lower() in message.lower()),"官方详细消息未公开")
    return Stop(f"S-UI {route.split('?')[0]}，HTTP {status}，{reason}。请在官方面板核对授权、失败对象及本机日志。")


class Panel:
    def __init__(self,state,*,use_initial=False,token=None):
        verify_sui_version()
        self.state = state
        self.origin=panel_origin(state)
        prefix=f"{self.origin}/{state['panel_path']}/"
        if use_initial and (credentials:=initial_admin_record()):
            try:
                name,password=credentials
                self.client=panel_opener(state,cookies=True)
                self.token=None
                self.base=prefix+"api/"
                self.call("login",{"user":name,"pass":password})
                self.call("settings")
                return
            except (Stop,ValueError,OSError):
                print("初装账号未通过官方回环登录。请使用现有管理员生成一次短期 Token。")
        if use_initial:
            panel_info(state,guided=True)
        self.base=prefix+"apiv2/"
        self.client=panel_opener(state)
        if token:
            self.token=token
            self.call("settings")
            return
        while True:
            self.token = getpass.getpass("请粘贴官方 S-UI API Token（不回显，空白取消）：").strip()
            if not self.token:
                raise Stop("已取消官方 API 授权。")
            if not re.fullmatch(r"[A-Za-z0-9_-]{24,100}",self.token):
                print("Token 格式不正确，请重试。")
                continue
            try:
                self.call("settings")
                return
            except Stop as exc:
                print(exc)
                if not confirm("保留参数，重试官方 API Token"):
                    raise

    def call(self, route, form=None, *, upload=None):
        headers={"Token":self.token} if self.token else {"Origin":self.origin}
        body=urllib.parse.urlencode(form).encode() if form is not None else None
        if upload is not None:
            boundary=secrets.token_hex(18)
            headers["Content-Type"]="multipart/form-data; boundary="+boundary
            prefix=f'--{boundary}\r\nContent-Disposition: form-data; name="db"; filename="backup.db"\r\nContent-Type: application/octet-stream\r\n\r\n'
            body=prefix.encode()+upload+f"\r\n--{boundary}--\r\n".encode()
        request = urllib.request.Request(self.base+route,data=body,headers=headers)
        status="未收到响应"
        try:
            with self.client.open(request,timeout=18) as response:
                status=response.status
                raw = response.read(12 * 1024**2 + 1)
                if len(raw) > 12 * 1024**2:
                    raise Stop("S-UI API 返回数据过大。")
                payload = json.loads(raw)
        except urllib.error.HTTPError as error:
            with error:
                try:
                    payload=json.loads(error.read(16385))
                except (ValueError,OSError):
                    payload={}
            raise panel_error(route,error.code,payload.get("msg") if isinstance(payload,dict) else None) from None
        except (OSError,ValueError):
            raise panel_error(route,status) from None
        if not isinstance(payload,dict) or payload.get("success") is not True:
            raise panel_error(route,status,payload.get("msg") if isinstance(payload,dict) else None)
        return payload.get("obj")

    def put(self, object_name, action, doc, client=None):
        form={"object":object_name,"action":action,"data":json.dumps(doc,ensure_ascii=False)}
        if client is not None:
            form["initUsers"]=str(client)
        try:
            return self.call("save",form)
        except Stop as error:
            raise Stop(f"官方对象 {object_name} / {action} 失败：{error}") from None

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
    with tempfile.TemporaryDirectory(prefix="viazen-tls-") as temp:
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


def sui_tls_directory(directory):
    account=pwd.getpwnam(ACCOUNT)
    if directory.is_symlink() or (directory.exists() and
            (not directory.is_dir() or directory.stat().st_uid!=0 or directory.stat().st_mode&0o022)):
        raise Stop("项目证书目录归属或权限异常，已停止。")
    directory.mkdir(mode=0o750,exist_ok=True)
    os.chown(directory,0,account.pw_gid)
    directory.chmod(0o750)
    return account.pw_gid


def verify_sui_tls_access(cert,key):
    for path in (cert,key):
        if operation(["runuser","-u",ACCOUNT,"--","test","-r",path],check=False).returncode:
            raise Stop("S-UI 服务用户无法读取项目证书或私钥。请核对属组及父目录的访问权限。")


def copy_tls(state,data,key_data):
    gid=sui_tls_directory(CERTS)
    cert=CERTS/"fullchain.pem"
    key=CERTS/"privkey.pem"
    for path,content in ((cert,data),(key,key_data)):
        atomic(path,content,0o640)
        os.chown(path,0,gid)
    verify_sui_tls_access(cert,key)
    return cert,key


CF_API_HOST="api.cloudflare.com"


def cf_api_address_families():
    """Local resolver view of the official API hostname; None means unknown."""
    try:
        rows=socket.getaddrinfo(CF_API_HOST,443,socket.AF_UNSPEC,socket.SOCK_STREAM)
    except OSError:
        return None
    return {row[0] for row in rows if row[0] in (socket.AF_INET,socket.AF_INET6)}


def cf_api_ipv6_socket(address, timeout=12, source_address=None):
    """IPv6-only socket creation, used only for the official Cloudflare API."""
    name,port=address
    if name.lower().rstrip(".")!=CF_API_HOST or port!=443:
        raise OSError("unexpected Cloudflare API destination")
    rows=socket.getaddrinfo(name,port,socket.AF_INET6,socket.SOCK_STREAM)
    deadline=time.monotonic()+timeout
    last_error=None
    for family,kind,proto,_,target in rows:
        if family!=socket.AF_INET6:
            continue
        remaining=deadline-time.monotonic()
        if remaining<=0:
            break
        conn=socket.socket(family,kind,proto)
        try:
            conn.settimeout(remaining)
            if source_address:
                conn.bind(source_address)
            conn.connect(target)
            conn.settimeout(timeout)
            return conn
        except OSError as exc:
            last_error=exc
            conn.close()
    raise OSError("Cloudflare API IPv6 connection unavailable") from last_error


class CFIPv6Connection(http.client.HTTPSConnection):
    def __init__(self,*args,**kwargs):
        super().__init__(*args,**kwargs)
        # HTTPConnection.connect calls this factory; HTTPSConnection keeps the
        # normal verified TLS hostname/CA/SNI checks and does not use a proxy.
        self._create_connection=cf_api_ipv6_socket


class CFIPv6Handler(urllib.request.HTTPSHandler):
    def __init__(self,source=None):
        super().__init__(context=ssl.create_default_context())
        self.source=source

    def https_open(self,req):
        return self.do_open(CFIPv6Connection,req,context=self._context,
                            source_address=(self.source,0) if self.source else None)


def cf_api_ipv6_preflight():
    """Unauthenticated, bounded TLS-only check; never sends the API token."""
    families=cf_api_address_families()
    if families is None:
        return "当前无法核对官方 API 的地址族（DNS 查询失败）。"
    if socket.AF_INET6 not in families:
        if socket.AF_INET in families:
            return "本机当前 DNS 对 api.cloudflare.com 仅返回 IPv4（A），无 IPv6（AAAA）；不能直接使用 VPS 公网 IPv6 /128 作为该 API 的来源限制。"
        return "本机当前未解析到 api.cloudflare.com 可用 A/AAAA。"
    conn=CFIPv6Connection(CF_API_HOST,443,timeout=4,context=ssl.create_default_context())
    try:
        conn.connect()
    except OSError:
        return "本机解析到了 api.cloudflare.com 的 IPv6 地址，但直接 IPv6 TLS 握手未通过；请核对 IPv6 路由、DNS64 与防火墙。"
    finally:
        conn.close()
    return "本机解析到了 api.cloudflare.com 的 IPv6 地址，直接 IPv6 TLS 握手通过；这并不证明 Token 的来源 IP 过滤已匹配（例如 DNS64/NAT64）。"


def cf_api_opener():
    """Opt-in per-process IPv6 strict mode. Never alter other HTTP callers."""
    mode=os.environ.get("VIAZEN_CF_API_FAMILY","system").strip().lower()
    source=os.environ.get("VIAZEN_CF_API_IPV6_SOURCE","").strip()
    if mode not in ("system","ipv6"):
        raise Stop("VIAZEN_CF_API_FAMILY 仅支持 system 或 ipv6。")
    if source and mode!="ipv6":
        raise Stop("指定 IPv6 来源地址时，须同时设置 VIAZEN_CF_API_FAMILY=ipv6。")
    handlers=[urllib.request.ProxyHandler({}),NoRedirect()]
    if mode=="ipv6":
        if source:
            source=valid_ip(source,6)
            if source not in public_ipv6_candidates():
                raise Stop("指定 Cloudflare API IPv6 来源地址当前未在本机可用接口上配置。")
        families=cf_api_address_families()
        if families is None or socket.AF_INET6 not in families:
            raise Stop("Cloudflare API IPv6 严格模式：官方 api.cloudflare.com 当前未解析到 IPv6 地址。未发送 Token，也不会自动降级 IPv4。请核对官方端点与当前 VPS DNS/IPv6 路径。")
        handlers.append(CFIPv6Handler(source))
    return urllib.request.build_opener(*handlers)


def cf_api_restriction_hint():
    try:
        diagnostic=cf_api_ipv6_preflight()
    except (OSError,ValueError):
        diagnostic="当前无法核对官方 API 的 IPv6 路径。"
    return (diagnostic+" 此 VPS 出口可能经共享 IPv4 NAT；Token 来源限制依据 Cloudflare 实际收到的源地址，"
            "不是节点发布的 AAAA 或 /128。/user/tokens/verify 不检查来源 IP 限制；即使显示有效也必须通过实际区域只读调用。"
            "请核对当前授权区域、来源 IP 和 Token 时段。不要修改其他 Token 或移除白名单；若出口动态且受限，请自行规划受控的授权来源和证书续期。")

def cloudflare(token, method, path, doc=None, *, missing_ok=False):
    req=urllib.request.Request("https://api.cloudflare.com/client/v4/"+path,method=method,
        data=json.dumps(doc).encode() if doc is not None else None,
        headers={"Authorization":"Bearer "+token,"Content-Type":"application/json"})
    opener=cf_api_opener()
    try:
        with opener.open(req,timeout=12) as response:
            data=json.loads(response.read(1024**2))
    except urllib.error.HTTPError as exc:
        status=exc.code
        if status==404 and method=="GET" and missing_ok:
            return None
        hint={400:"请求无效或记录冲突",401:"认证失败，请核对 Token 是否有效或过期",
              403:"权限不足或不符合 Token 的访问限制",404:"区域或记录不存在，或授权不可见",
              429:"请求过于频繁，请稍后重试"}.get(status,"服务暂时无法处理请求")
        error=CloudflareAuthorization if status in (401,403) else Stop
        diagnostic=" "+cf_api_restriction_hint() if status==403 else ""
        raise error(f"Cloudflare HTTP {status}：{hint}。{diagnostic}") from None
    except OSError:
        if os.environ.get("VIAZEN_CF_API_FAMILY","system").strip().lower()=="ipv6":
            raise Stop("Cloudflare API IPv6 严格模式连接失败；没有自动降级 IPv4。请核对官方端点 AAAA、本机 IPv6 路由、来源地址与 TLS。") from None
        raise Stop("连接 Cloudflare 超时或网络不可达。") from None
    except ValueError:
        raise Stop("Cloudflare 返回内容无法解析。") from None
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
        opener=urllib.request.build_opener(NoRedirect(),urllib.request.ProxyHandler({}))
        with opener.open("https://api.cloudflare.com/client/v4/ips",timeout=15) as response:
            data=response.read(16385)
        if len(data)>16384:
            raise ValueError("oversized public endpoint response")
        official=json.loads(data)
        if not isinstance(official,dict) or official.get("success") is not True:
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


DOH_FALLBACK_IPS={
    "cloudflare-dns.com":("1.1.1.1","1.0.0.1","2606:4700:4700::1111"),
    "dns.google":("8.8.8.8","8.8.4.4","2001:4860:4860::8888"),
}
DOH_IP_CACHE={}


class AuthoritativePort53Blocked(Stop):
    pass


def _doh_json_via_ip(host_name,ip_addr,path_query,timeout=3):
    ctx=ssl.create_default_context()
    ctx.check_hostname=True
    ctx.verify_mode=ssl.CERT_REQUIRED
    raw_sock=socket.create_connection((ip_addr,443),timeout=timeout)
    try:
        tls_sock=ctx.wrap_socket(raw_sock,server_hostname=host_name)
    except Exception:
        raw_sock.close()
        raise
    conn=http.client.HTTPSConnection(host_name,443,timeout=timeout,context=ctx)
    conn.sock=tls_sock
    try:
        conn.request("GET",path_query,headers={"Host":host_name,"Accept":"application/dns-json","Connection":"close"})
        resp=conn.getresponse()
        if resp.status!=200:
            raise urllib.error.HTTPError(f"https://{host_name}{path_query}",resp.status,resp.reason,resp.headers,None)
        return json.loads(resp.read(65537))
    finally:
        conn.close()


def dns_response(resolver,domain,kind):
    query=urllib.parse.urlencode({"name":domain,"type":kind})
    parsed=urllib.parse.urlsplit(resolver)
    host_name=(parsed.hostname or "").lower()
    path_query=(parsed.path or "/")+"?"+query
    data=None
    cached=DOH_IP_CACHE.get(host_name)
    if cached:
        try:
            data=_doh_json_via_ip(host_name,cached,path_query,timeout=3)
        except (OSError,ValueError,http.client.HTTPException,urllib.error.URLError):
            DOH_IP_CACHE.pop(host_name,None)
    if data is None:
        client=urllib.request.build_opener(NoRedirect(),urllib.request.ProxyHandler({}))
        request=urllib.request.Request(resolver+"?"+query,headers={"Accept":"application/dns-json"})
        try:
            with client.open(request,timeout=3) as response:
                data=json.loads(response.read(65537))
        except (urllib.error.URLError,OSError) as primary_exc:
            fallbacks=DOH_FALLBACK_IPS.get(host_name)
            if not fallbacks:
                raise
            last_exc=primary_exc
            for ip_addr in fallbacks:
                try:
                    data=_doh_json_via_ip(host_name,ip_addr,path_query,timeout=3)
                    DOH_IP_CACHE[host_name]=ip_addr
                    break
                except (OSError,ValueError,http.client.HTTPException,urllib.error.URLError) as fb_exc:
                    last_exc=fb_exc
            else:
                raise last_exc
    if data.get("Status") not in (0,3) or data.get("TC"):
        raise Stop("DNS 服务失败或当前无完整答案。")
    return data


def soa_negative_ttl(rows):
    valid=[]
    for row in rows:
        if row.get("type")==6:
            try:
                valid.append(max(0,min(int(row["TTL"]),int(row["data"].split()[-1]))))
            except (ValueError,KeyError,TypeError,IndexError):
                continue
    return min(valid,default=0)


def public_dns_snapshot(resolver,domain):
    addresses=set()
    ttls=[]
    negatives=[]
    nxdomain=False
    for kind,family in ((1,4),(28,6)):
        data=dns_response(resolver,domain,kind)
        rows=[row for row in data.get("Answer",[]) if row["type"]==kind]
        if not rows:
            negatives.append((family,soa_negative_ttl(data.get("Authority",[]))))
        for row in rows:
            address=ipaddress.ip_address(row["data"])
            if address.version!=family:
                raise Stop("公共 DNS 地址类型不匹配。")
            addresses.add(str(address))
            ttls.append(int(row["TTL"]))
        nxdomain |= data["Status"]==3
    return addresses,min(ttls,default=0),dict(negatives),nxdomain


def public_dns_addresses(resolver,domain):
    addresses,_,_,nxdomain=public_dns_snapshot(resolver,domain)
    if nxdomain:
        raise Stop("公共递归 DNS 返回 NXDOMAIN（域名不存在）。")
    return addresses


def authority_servers(zone):
    answer_sets=[]
    for resolver in PUBLIC_DNS_RESOLVERS:
        data=dns_response(resolver,zone,2)
        answer_sets.append({host(row["data"].rstrip(".")) for row in data.get("Answer",[])
                            if row["type"]==2 and row["name"].lower().rstrip(".")==zone})
    if answer_sets[0]!=answer_sets[1] or not 1<=len(answer_sets[0])<=8:
        raise Stop("公共递归对区域 NS 的委派尚未一致。")
    result={}
    for name in sorted(answer_sets[0]):
        ips=dns_addresses(name)
        if not ips:
            ips=public_dns_addresses(PUBLIC_DNS_RESOLVERS[0],name)
        if not ips:
            raise Stop(f"权威服务器 {name} 无法解析。")
        result[name]=sorted(ips,key=lambda ip:(ipaddress.ip_address(ip).version,ip))
    return result


AUTHORITATIVE_PREFER_TCP=False


def authoritative_dns(server_ips,domain):
    global AUTHORITATIVE_PREFER_TCP
    values=set()
    ttls=[]
    cname=False
    v4=[ip for ip in server_ips if ":" not in ip]
    v6=[ip for ip in server_ips if ":" in ip]
    candidates=([v4[0]] if v4 else [])+([v6[0]] if v6 else [])
    if len(candidates)<2:
        candidates.extend(ip for ip in server_ips if ip not in candidates)
    candidates=candidates[:2]
    for kind in ("A","AAAA"):
        transports=(("+tcp",),()) if AUTHORITATIVE_PREFER_TCP else ((),("+tcp",))
        saw_reply=False
        reply=None
        for addr in candidates:
            matched=False
            for extra in transports:
                try:
                    reply=subprocess.run(["dig","@"+addr,domain+".",kind,*extra,"+norecurse","+time=2","+tries=1",
                                          "+noall","+comments","+answer"],capture_output=True,text=True,timeout=4)
                except subprocess.TimeoutExpired:
                    continue
                flags=re.search(r"^;; flags: ([^;]+);",reply.stdout,re.M)
                status=re.search(r"status: (NOERROR|NXDOMAIN),",reply.stdout)
                if reply.returncode==0 and flags and status:
                    saw_reply=True
                    if "aa" in flags[1].split():
                        if extra==("+tcp",):
                            AUTHORITATIVE_PREFER_TCP=True
                        matched=True
                        break
            if matched:
                break
        else:
            if saw_reply:
                raise Stop("权威查询被转介或未返回权威答案。")
            raise AuthoritativePort53Blocked("权威查询超时（UDP/53 与 TCP/53 均无有效权威响应）。")
        for row in reply.stdout.splitlines():
            fields=row.split()
            if len(fields)!=5 or fields[0].lower().rstrip(".")!=domain or fields[2]!="IN":
                continue
            if fields[3]==kind:
                values.add(str(ipaddress.ip_address(fields[4])))
                ttls.append(int(fields[1]))
            elif fields[3]=="CNAME":
                cname=True
    return values,min(ttls,default=0),cname


def verify_edge_dns(domain,nets,*,wait=True):
    networks = [ipaddress.ip_network(n) for family in nets.values() for n in family]
    def edge(values):
        return bool(values) and all(any(ipaddress.ip_address(address) in n for n in networks) for address in values)
    return verify_dns_match(domain,edge,"代理记录须解析到 Cloudflare 官方边缘网段。",wait=wait)


def dns_plan(state, roles):
    result = {}
    uses={}
    for role in roles:
        if role=="panel":
            name=state["wizard"]["admin"]["host"]
        elif role=="store-admin":
            name=(state.get("migration_hosts") or {}).get("store-admin") or store_admin_host(state)
        elif role=="aggregate":
            name=(state.get("migration_hosts") or {}).get("aggregate") or (state.get("wizard",{}).get("aggregate") or {}).get("host")
            if not name:
                raise Stop("未指定正式聚合目标域名。")
        else:
            name = sub_host(state) if role == "subscription" else ingress(state,role)["host"]
        protect_domain(name)
        orange=role=="cdn" or (role=="subscription" and state.get("subscription_front")=="cdn")
        if role == "tunnel":
            uuid_text = ingress(state,role)["tunnel"]
            targets=[("CNAME",uuid_text+".cfargotunnel.com")]
            orange=True
        else:
            store_net=(state.get("store_admin") or {}).get("network") or (state.get("wizard",{}).get("store_admin") or {}).get("network")
            if role=="store-admin" and store_net and not ipv4_enabled(state):
                raise Stop("纯 IPv6 主机不支持 IPv4 来源白名单，请改用独立密码或 SSH 管理。")
            primary_only=(orange or
                          (role=="store-admin" and (bool(store_net) or not ipv6_enabled(state))) or
                          (role=="panel" and (state.get("wizard",{}).get("admin") or {}).get("kind")!="native"))
            addresses=(state["address"],) if primary_only else selected_addresses(state)
            targets=[("AAAA" if ":" in address else "A",address) for address in addresses]
        records=[{"name":name,"type":kind,"content":content,"proxied":orange} for kind,content in targets]
        if name in result and result[name]!=records:
            raise Stop("入口不能共用条件冲突的 DNS 记录。")
        result[name]=records
        uses.setdefault(name,set()).add(role)
    for name,records in result.items():
        comment="ViaZen "+state["label"]+" | "+",".join(sorted(uses[name]))
        if identity:=state.get("server_identity"):
            comment+=" | host:"+identity
        for record in records:
            record["comment"]=comment
    return [record for records in result.values() for record in records]


def cf_route(zone, token):
    protect_domain(zone)
    zones=cloudflare(token,"GET","zones?"+urllib.parse.urlencode({"name":zone,"status":"active"}))
    if len(zones)!=1 or zones[0].get("name")!=zone or not re.fullmatch(r"[0-9a-f]{32}",zones[0].get("id","")):
        raise Stop("无法唯一确认指定 Cloudflare 区域。")
    return "zones/"+zones[0]["id"]+"/dns_records"


def record_matches(existing, wanted):
    if (existing.get("type")!=wanted["type"] or existing.get("name")!=wanted["name"] or
            existing.get("proxied") is not wanted["proxied"]):
        return False
    actual=str(existing.get("content"))
    content=wanted["content"]
    if wanted["type"] in ("A","AAAA"):
        address=ip_identity(content)
        return address is not None and address==ip_identity(actual)
    return actual.rstrip(".").lower()==content.rstrip(".").lower()


def dns_api_plan(zone, records, token, *, write, allow_missing=False, legacy_ids=None, confirm_legacy=False,
                 reclaim_ids=None, allow_reclaim=False, reclaim_out=None):
    protect_domain(zone)
    grouped={}
    for expected in records:
        name,kind=expected["name"],expected["type"]
        protect_domain(name)
        if not name.endswith("."+zone) or name.split(".")[0] in {"www","mail","smtp","imap","pop","autodiscover"}:
            raise Stop("只允许操作明确指定区域中的节点子域名。")
        group=grouped.setdefault(name,{})
        if kind not in {"A","AAAA","CNAME"} or kind in group or group and (kind=="CNAME" or "CNAME" in group):
            raise Stop(f"{name} 的 DNS 计划包含不兼容或重复记录。")
        group[kind]=expected
    route=cf_route(zone,token)
    checked={}
    missing=[]
    reclaim_updates=[]

    def slot(name,kind):
        return name if len(grouped[name])==1 else name+"/"+kind

    def pinned_reclaim(expected):
        if not reclaim_ids:
            return None
        return reclaim_ids.get(slot(expected["name"],expected["type"])) or reclaim_ids.get(expected["name"])

    def authorized(actual,expected):
        if not record_matches(actual,expected):
            return False
        marker=dns_identity(expected)
        if not marker:
            return True
        found=dns_identity(actual)
        if found==marker:
            return True
        if not found and bool(actual.get("id")):
            return bool(not write and confirm_legacy or legacy_ids is not None
                        and actual["id"] in (legacy_ids.get(slot(expected["name"],expected["type"])),
                                             legacy_ids.get(expected["name"])))
        if found and bool(actual.get("id")):
            if not write and allow_reclaim:
                return True
            pinned=pinned_reclaim(expected)
            if isinstance(pinned,dict) and pinned.get("id")==actual.get("id") and pinned.get("comment")==(actual.get("comment") or ""):
                return True
        return False

    def read_group(name):
        query="?"+urllib.parse.urlencode({"name":name,"per_page":100})
        matches=cloudflare(token,"GET",route+query)
        found={}
        for actual in matches:
            kind=actual.get("type")
            if kind in found or kind not in grouped[name] or not authorized(actual,grouped[name][kind]):
                raise Stop(f"{name} 的 DNS 类型、目标、代理状态或归属与部署计划冲突。")
            found[kind]=actual
        return found

    for name,group in grouped.items():
        found=read_group(name)
        for kind,record in group.items():
            if kind in found:
                actual=found[kind]
                key=slot(name,kind)
                checked[key]=actual.get("id")
                marker=dns_identity(record)
                actual_marker=dns_identity(actual)
                if marker and actual_marker and actual_marker!=marker:
                    if reclaim_out is not None:
                        reclaim_out[key]={"id":actual.get("id"),"comment":actual.get("comment") or ""}
                    if write:
                        reclaim_updates.append((actual.get("id"), actual.get("comment") or "", record))
                    else:
                        print(name,kind,"现有同地址记录带旧主机标记，待确认认领。")
                else:
                    print(name,kind,"现有记录一致。")
            elif write or allow_missing:
                missing.append(record)
            else:
                raise Stop(f"{name} 缺少计划中的 {kind} 记录。")
    if not write:
        return checked
    added=[]
    reclaimed=[]
    try:
        for identifier, old_comment, record in reclaim_updates:
            name,kind=record["name"],record["type"]
            if not re.fullmatch(r"[a-f0-9]{32}",identifier or ""):
                raise Stop(f"{name} 的历史记录编号无效，无法刷新归属标记。")
            cloudflare(token,"PATCH",route+"/"+identifier,{"comment":record["comment"]})
            reclaimed.append((identifier, old_comment, record))
            actual=cloudflare(token,"GET",route+"/"+identifier)
            if not record_matches(actual,record) or actual.get("comment")!=record["comment"]:
                raise Stop(f"{name} {kind} 刷新主机归属标记后未通过回读验证。")
            print(name,kind,"已刷新同地址记录的主机归属标记并回读一致。")
        for record in missing:
            name,kind=record["name"],record["type"]
            if kind in read_group(name):
                continue
            made=cloudflare(token,"POST",route,dict(record,ttl=1 if record["proxied"] else 300))
            identifier=made.get("id","")
            if not re.fullmatch(r"[a-f0-9]{32}",identifier):
                raise Stop("Cloudflare 未返回可核对的新增记录编号。")
            added.append((identifier, record))
            actual=cloudflare(token,"GET",route+"/"+identifier)
            if not record_matches(actual,record) or ("comment" in record and actual.get("comment")!=record["comment"]):
                raise Stop("新增记录未通过回读验证。")
            if (read_group(name).get(kind) or {}).get("id")!=identifier:
                raise Stop(f"{name} {kind} 出现并发记录，正在撤回本次创建的记录。")
            print(name,kind,"创建并回读一致。")
        for name,group in grouped.items():
            if set(read_group(name))!=set(group):
                raise Stop(f"{name} 的最终 DNS 回读缺少计划中的记录。")
    except (Stop,OSError,KeyboardInterrupt):
        for identifier,expected in reversed(added):
            try:
                actual=cloudflare(token,"GET",route+"/"+identifier)
                if record_matches(actual,expected) and actual.get("comment")==expected.get("comment"):
                    cloudflare(token,"DELETE",route+"/"+identifier)
                    print(expected["name"],"本次新增记录已撤回。")
            except (Stop,OSError):
                print(expected["name"],"未能撤回，请在 Cloudflare 核对。")
        for identifier, old_comment, expected in reversed(reclaimed):
            try:
                cloudflare(token,"PATCH",route+"/"+identifier,{"comment":old_comment})
                print(expected["name"],"已恢复同地址记录原主机归属标记。")
            except (Stop,OSError):
                print(expected["name"],"未能恢复原主机归属标记，请在 Cloudflare 核对。")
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
    return apply_dns_retry(zone,records)


CF_SESSION_TOKENS={}


def apply_dns_retry(zone,records,token="",*,legacy_ids=None,reclaim_ids=None):
    while True:
        token=token or cloudflare_token(zone)
        try:
            dns_api_plan(zone,records,token,write=True,legacy_ids=legacy_ids,reclaim_ids=reclaim_ids)
            CF_SESSION_TOKENS[zone]=token
            return token
        except Stop as exc:
            print(exc)
            if isinstance(exc,CloudflareAuthorization):
                CF_SESSION_TOKENS.pop(zone,None)
                token=""
            if not confirm("保留当前计划，重试 Cloudflare"):
                raise Stop("DNS 尚未完成，可从向导续接。") from None


def cloudflare_token(zone=""):
    if zone and zone in CF_SESSION_TOKENS:
        return CF_SESSION_TOKENS[zone]
    while True:
        value=getpass.getpass("限目标区域的 Cloudflare Token（不回显，空白取消）：").strip()
        if not value:
            raise Stop("已取消 Cloudflare 授权。")
        if re.fullmatch(r"[A-Za-z0-9_-]{25,120}",value):
            return value
        print("Token 格式错误，请重新输入。")


def require_cloudflare_edge_settings(zone,token,*,hostname="",websockets=False,configure=False):
    base=cf_route(zone,token).rsplit("/",1)[0]
    route=base+"/settings/"
    try:
        ssl_mode=cloudflare(token,"GET",route+"ssl").get("value")
        websocket_mode=cloudflare(token,"GET",route+"websockets").get("value") if websockets else None
    except CloudflareAuthorization as exc:
        CF_SESSION_TOKENS.pop(zone,None)
        raise CloudflareAuthorization(f"{exc} CDN 预检需要此区域的 Zone Settings Read（区域设置读取）；直连继续保留。") from None
    strict=ssl_mode=="strict"
    conflicting=False
    rules=None
    endpoint=base+"/rulesets/phases/http_config_settings/entrypoint"
    if hostname:
        protect_domain(hostname)
        if not hostname.endswith("."+zone):
            raise Stop("代理主机名不属于授权 Cloudflare 区域。")
        try:
            rules=cloudflare(token,"GET",endpoint,missing_ok=True)
        except CloudflareAuthorization as exc:
            CF_SESSION_TOKENS.pop(zone,None)
            raise CloudflareAuthorization(f"{exc} 核对主机名专用严格规则还需要此区域的 Config Settings Read（配置规则读取）。") from None
        for rule in (rules or {}).get("rules",[]):
            if not rule.get("enabled",True) or rule.get("action")!="set_config":
                continue
            setting=(rule.get("action_parameters") or {}).get("ssl")
            if not setting:
                continue
            expression=rule.get("expression","").strip().removeprefix("(").removesuffix(")").strip()
            match=re.fullmatch(r'http\.host\s+eq\s+"([a-z0-9.-]+)"',expression)
            if match and match[1]==hostname:
                strict=setting=="strict"
                conflicting |= not strict
            elif not match:
                conflicting=True
                if setting!="strict":
                    strict=False
    if configure and hostname and not strict and not conflicting and (not websockets or websocket_mode=="on"):
        rule={"action":"set_config","action_parameters":{"ssl":"strict"},
              "expression":f'http.host eq "{hostname}"',"description":f"ViaZen strict origin for {hostname}",
              "enabled":True}
        try:
            if rules is None:
                cloudflare(token,"POST",base+"/rulesets",{"name":"Configuration rules","kind":"zone",
                           "phase":"http_config_settings","rules":[rule]})
            elif re.fullmatch(r"[a-f0-9]{32}",rules.get("id","")):
                cloudflare(token,"POST",base+"/rulesets/"+rules["id"]+"/rules",rule)
            else:
                raise Stop("Cloudflare 未返回可核对的配置规则集编号。")
        except CloudflareAuthorization as exc:
            raise CloudflareAuthorization(f"{exc} 自动新增主机名规则需要目标区域 Config Settings Write。") from None
        require_cloudflare_edge_settings(zone,token,hostname=hostname,websockets=websockets)
        print("Cloudflare 已回读该主机名的 Full (strict) 专用规则。")
        return
    missing=[]
    if not strict:
        missing.append("区域或该主机名尚未验证为 Full (strict)")
        if conflicting:
            missing.append("有可能影响该主机名的既有 SSL 规则，需人工核对")
    if websockets and websocket_mode!="on":
        missing.append("区域 WebSocket 尚未启用")
    if missing:
        raise PrerequisitePending("Cloudflare CDN 条件待处理："+ "；".join(missing)+"。核对后从菜单 01 续接。")


def check_cloudflare_token(zone,token,*,cdn=False):
    if not token:
        return
    try:
        info=cloudflare(token,"GET","user/tokens/verify")
        if isinstance(info,dict) and info.get("status")=="active":
            expires=info.get("expires_on") or "未返回截止时间"
            print("Cloudflare Token 状态有效，截止时间",expires)
        else:
            print("Cloudflare Token 状态未确认，请核对生效时段、过期时间和来源 IP 限制。")
    except Stop:
        print("未能从个人 Token 接口核对状态。继续用目标区域的实际只读调用验证。")
    cf_route(zone,token)
    print(f"目标区域 {zone} 可读取。部署所需最小 Token 权限清单：")
    print("  Zone → Zone → Read（查询目标区域编号，已通过本次读取）")
    print("  1) Zone → DNS → Edit（DNS 记录自动创建与核验）")
    if cdn:
        print("  2) Zone → Zone Settings → Read（核对区域 SSL 与 WebSocket 状态）")
        print("  3) Zone → Config Settings → Read（核对 CDN 主机名专用 Full (strict) 规则）")
        print("  4) Zone → Config Settings → Edit（仅当区域非全局 Full (strict) 且需自动补建主机名规则时需要）")
    print("说明：写权限仅在实际写入时由 Cloudflare 验证；Token 来源限制匹配 API 实际看到的出口 IP（NAT / DNS64 可能不同于发布的节点 IP），Verify Token 本身不检查来源 IP。")


def check_planned_cdn(state,token,*,configure=False):
    zone=state["zone"]
    entry=ingress(state,"cdn")
    if not zone or not entry:
        raise Stop("请先确认 Cloudflare 区域及 CDN 主机名。")
    require_cloudflare_edge_settings(zone,token,hostname=entry["host"],websockets=True,configure=configure)


def check_subscription_edge(name,address,zone,p,dns_token=""):
    if p not in CDN_PORTS and p!=443:
        raise Stop("订阅端口不属于 Cloudflare 支持的 HTTPS 端口。")
    nets=cloud_nets()
    addresses=verify_edge_dns(name,nets)
    token=dns_token or cloudflare_token(zone)
    if not re.fullmatch(r"[A-Za-z0-9_-]{25,120}",token):
        raise Stop("橙云订阅须核对代理记录及 Full (strict)。")
    dns_api_plan(zone,[{"name":name,"type":"A","content":address,"proxied":True}],token,write=False)
    require_cloudflare_edge_settings(zone,token,hostname=name)
    return nets,addresses


def check_mihomo_profile_body(body, *, variant, provider_url=None):
    """Validate the managed Standard/Chain profile shape without a new package dependency.
    This is a check of ViaZen's generated format, not a general YAML parser."""
    def bad():
        raise Stop("恢复的 Mihomo 完整规则正文未通过格式与版本验证。")
    if variant not in ("standard","chain") or not body or len(body)>8*1024**2:
        bad()
    try:
        text=body.decode("utf-8")
    except UnicodeError:
        bad()
    if re.search(r"[\x00-\x08\x0b-\x1f\x7f]",text) or "\t" in text:
        bad()
    version=f"# ViaZen {variant.title()} {EMBEDDED_MIHOMO_RULES_VERSION} Universal Mihomo Routing Profile"
    lines=text.splitlines()
    if not any(line.startswith(version) for line in lines):
        bad()
    parts={}
    key=None
    for line in lines:
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        if not line.startswith(" "):
            match=re.fullmatch(r"([a-z][a-z0-9-]*):(?: (.*))?",line)
            if not match or match[1] in parts:
                bad()
            key=match[1]
            parts[key]=[match[2] or ""]
        elif key is None:
            bad()
        else:
            parts[key].append(line)
    required={"mixed-port","mode","profile","dns","proxy-groups","rule-providers","rules"}
    if not required<=parts.keys() or parts["mode"]!=["rule"]:
        bad()
    def block(name):
        if name not in parts or parts[name][0] or len(parts[name])<2:
            bad()
        return parts[name][1:]
    groups=block("proxy-groups")
    rule_providers=block("rule-providers")
    rules=block("rules")
    # Both static and live writers use JSON-quoted names/rules in the managed list.
    try:
        group_names=[json.loads(line[len("  - name: "):]) for line in groups if line.startswith("  - name: ")]
        decoded_rules=[json.loads(line[4:]) for line in rules if line.startswith("  - ")]
    except ValueError:
        bad()
    if (not group_names or any(not isinstance(x,str) or not x for x in group_names) or
            len(group_names)!=len(set(group_names)) or not any(line.startswith("  ") for line in rule_providers) or
            len(decoded_rules)!=len(rules) or len(decoded_rules)<2 or
            any(not isinstance(x,str) or "," not in x for x in decoded_rules) or
            not decoded_rules[-1].startswith("MATCH,")):
        bad()
    if variant=="standard":
        provider=block("proxy-providers")
        if ("proxies" in parts or not provider_url or "  viazen:" not in provider or
                "    type: http" not in provider or f"    url: {_yaml_q(provider_url)}" not in provider):
            bad()
    else:
        nodes=block("proxies")
        if "proxy-providers" in parts:
            bad()
        try:
            proxies=[json.loads(line[4:]) for line in nodes if line.startswith("  - ")]
        except ValueError:
            bad()
        if (len(proxies)!=len(nodes) or not proxies or
                any(not isinstance(row,dict) or not all(row.get(k) for k in ("name","type","server","port")) for row in proxies)):
            bad()
    # Where available, also parse the complete YAML safely. No package install is
    # required: the generated schema validation above is the portable baseline.
    try:
        import yaml
    except ImportError:
        return
    try:
        doc=yaml.safe_load(text)
    except Exception:
        bad()
    if (not isinstance(doc,dict) or not isinstance(doc.get("proxy-groups"),list) or
            not isinstance(doc.get("rules"),list) or not isinstance(doc.get("rule-providers"),dict)):
        bad()
    if variant=="standard" and (not isinstance(doc.get("proxy-providers"),dict) or
            not isinstance(doc["proxy-providers"].get("viazen"),dict) or doc["proxy-providers"]["viazen"].get("url")!=provider_url):
        bad()
    if variant=="chain" and not isinstance(doc.get("proxies"),list):
        bad()


def check_public_subscription(url,addresses,*,mihomo_variant=None):
    target=urllib.parse.urlsplit(url)
    ctx=ssl.create_default_context()
    for address in sorted(addresses,key=lambda value:(ipaddress.ip_address(value).version,value))[:4]:
        try:
            with socket.create_connection((address,target.port or 443),timeout=5) as raw:
                with ctx.wrap_socket(raw,server_hostname=target.hostname) as conn:
                    request=f"GET {target.path} HTTP/1.1\r\nHost: {target.netloc}\r\nConnection: close\r\n\r\n"
                    conn.sendall(request.encode("ascii"))
                    with contextlib.closing(http.client.HTTPResponse(conn)) as reply:
                        reply.begin()
                        if (reply.status!=200 or
                                "no-store" not in reply.headers.get("Cache-Control","").lower() or
                                reply.headers.get("CF-Cache-Status","").upper() in {"HIT","STALE","UPDATING"} or
                                reply.headers.get("Content-Type","").lower().split(";")[0].strip() in
                                {"text/html","application/json","application/problem+json"}):
                            raise Stop("公网订阅未通过下载或私密缓存校验。")
                        body=reply.read(8*1024**2+1)
                        if len(body)>8*1024**2:
                            raise Stop("公网订阅正文超出检查上限。")
                        if mihomo_variant is None:
                            check_uri_body(body)
                        else:
                            mime=reply.headers.get("Content-Type","").lower().split(";")[0].strip()
                            if mime not in {"application/yaml","text/yaml","application/x-yaml","text/x-yaml"}:
                                raise Stop("恢复的 Mihomo 订阅 Content-Type 不是 YAML。")
                            provider=urllib.parse.urlunsplit((target.scheme,target.netloc,target.path.rsplit("/",1)[0]+"/mihomo-provider","",""))
                            check_mihomo_profile_body(body,variant=mihomo_variant,provider_url=provider)
                        return
        except (OSError,http.client.HTTPException):
            continue
    raise Stop("订阅无法通过已验证的入口地址下载，私密 URL 已隐藏。")


def check_direct_subscription(url,addresses,*,mihomo_variant=None):
    for address in addresses:
        if mihomo_variant is None:
            check_public_subscription(url,[address])
        else:
            check_public_subscription(url,[address],mihomo_variant=mihomo_variant)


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


def subscription(state,name,mode=None,*,external=False,reject=False,user_agent="ViaZen/1.1.1",connect_address="127.0.0.1",headers=None):
    domain=sub_host(state)
    address=url_host(domain)
    url=f"https://{address}:{state['sub_port']}/{state['sub_path']}/{urllib.parse.quote(name,safe='')}"
    suffix="?format="+mode if mode in ("clash","json","happ") else ""
    if external:
        return url+suffix
    raw = socket.create_connection((connect_address,state["sub_port"]),timeout=8)
    try:
        with ssl.create_default_context().wrap_socket(raw,server_hostname=domain) as conn:
            request=(
                f"GET /{state['sub_path']}/{urllib.parse.quote(name,safe='')}{suffix} HTTP/1.1\r\n"
                f"Host: {address}:{state['sub_port']}\r\nUser-Agent: {user_agent}\r\nConnection: close\r\n\r\n"
            )
            conn.sendall(request.encode("ascii"))
            response=http.client.HTTPResponse(conn)
            response.begin()
            if reject:
                if response.status not in (400,403,404):
                    raise Stop("未授权请求未被明确拒绝。")
                return b""
            if response.status!=200:
                raise Stop(f"官方订阅返回 HTTP {response.status}。请核对客户端状态及私密订阅地址。")
            if "no-store" not in (response.getheader("Cache-Control") or "").lower():
                raise Stop("官方订阅响应缺少私密缓存控制。")
            if not (response.getheader("Content-Type") or "").lower().startswith("text/plain"):
                raise Stop("官方订阅未返回预期的文本类型。")
            if headers is not None:
                headers.update({field:bool(response.getheader(field)) for field in
                                ("Profile-Title","Subscription-Userinfo","Profile-Update-Interval","Profile-Web-Page-Url")})
            result=response.read(8*1024**2+1)
            if len(result)>8*1024**2:
                raise Stop("订阅响应过大。")
            return result
    finally:
        raw.close()


def settings(panel,state,cert,key):
    expected={"webListen":direct_listen(state) if state.get("native_admin") else "127.0.0.1","subListen":direct_listen(state),"subDomain":sub_host(state),
              "subCertFile":str(cert),"subKeyFile":str(key),"subEncode":"true",
              "subCustomHeaders":"Cache-Control: private, no-store\nReferrer-Policy: no-referrer"}
    if state.get("node_naming"):
        expected["subRemarkPrefix"]="false"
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


def check_webroot(value,names,*,ipv6=False):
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
            literal=ip_identity(name)
            loopbacks=("::1",) if literal and literal.version==6 else ("127.0.0.1","::1") if ipv6 else ("127.0.0.1",)
            for loopback in loopbacks:
                conn=http.client.HTTPConnection(loopback,80,timeout=5)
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


def certificate_material(names, purpose, *, edge=False, email_hint="", dns_token="", automatic=False, ipv6=False, force_dns01=False):
    ips=[name for name in names if ip_identity(name)]
    if ips and (len(ips)!=1 or len(names)!=1 or not ip_identity(ips[0]).is_global):
        raise Stop("公网 IP 证书当前每张只管理一个已确认 IP。")
    for name in names:
        protect_domain(name)
    default="3" if dns_token and not ips else "2"
    choice="3" if force_dns01 else default if automatic else ask("证书方式 2 智能自动申请；1 高级导入；3 强制 DNS-01；4 现有 HTTP Webroot",default)
    if choice=="1":
        cert=Path(ask("证书完整链文件"))
        key=Path(ask("私钥文件路径"))
        return verify_names(cert,key,names),"import"
    if choice not in ("2","3","4") or (choice=="3" and ips) or (choice=="4" and edge):
        raise Stop("所选验证方式不适用。IP 证书使用公开 HTTP-01。")
    dns=bool((edge or choice=="3") and not ips)
    webroot=None
    if choice=="4":
        webroot=check_webroot(ask("现有 HTTP 验证路由对应的 Webroot 绝对路径"),names,ipv6=ipv6)
    elif not dns and 80 in used_ports():
        raise Stop("TCP 80 已被占用。请使用现有 HTTP Webroot、适用的 DNS-01 或导入证书。")
    email=email_hint or ask("Let's Encrypt 邮箱")
    if not re.fullmatch(r"[^@\s]+@[^@\s]+\.[^@\s]+",email):
        raise Stop("请输入有效邮箱。")
    print("待签发身份", "、".join(names))
    if not dns:
        print("请确认公网 TCP 80、NAT 或云安全组实际可达，并确认这些地址由你控制。")
    if not automatic and not confirm("确认签发和 Let's Encrypt 服务条款"):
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
        token=dns_token or cloudflare_token()
        atomic(credential,"dns_cloudflare_api_token = "+token+"\n")
        auth=["--dns-cloudflare","--dns-cloudflare-credentials",credential,"--dns-cloudflare-propagation-seconds","60"]
    elif webroot:
        auth=["--webroot","--webroot-path",webroot]
    else:
        auth=["--standalone","--preferred-challenges","http"]
        if not (ipv6 or ips and ip_identity(ips[0]).version==6):
            auth.extend(("--http-01-address","0.0.0.0"))
    identity=["--ip-address",ips[0],"--preferred-profile","shortlived"] if ips else [
        part for identity in names for part in ("-d",identity)]
    args=[*acme_cli(executable),"certonly","--non-interactive","--agree-tos","--email",email,"--cert-name",name,*auth,*identity]
    cert_label="、".join(names)
    timeout_sec=420
    print_step_progress(f"证书签发（{cert_label}）",1,5,"已就绪 Certbot 与挑战参数")
    try:
        with (contextlib.nullcontext() if dns else acme_firewall()):
            started_cert=time.monotonic()
            proc=subprocess.Popen([str(i) for i in args],stdin=subprocess.DEVNULL,
                                  stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,start_new_session=True)
            try:
                print_step_progress(f"证书签发（{cert_label}）",2,5,"Certbot 已启动，等待返回")
                last_report=0.0
                interval=5 if ansi_enabled() else 15
                while (rc:=proc.poll()) is None:
                    elapsed=time.monotonic()-started_cert
                    if elapsed>=timeout_sec:
                        print(c_text(f"[超时] 证书签发（{cert_label}）等待预算已达 100%（{fmt_duration(elapsed)}），ACME 仍未完成。","red"),flush=True)
                        raise Stop("可信证书签发超时。")
                    if elapsed-last_report>=interval:
                        budget_pct=min(99,int(elapsed*100/timeout_sec))
                        remaining=timeout_sec-elapsed
                        if PROGRESS is not None:
                            PROGRESS.render(wait={"step_pct":40,"budget_pct":budget_pct,"domain":cert_label,
                                                  "task":"Certbot 尚未退出，签发状态待确认","elapsed":elapsed,"remaining":remaining})
                        else:
                            print(f"[等待中] 证书 {cert_label} · 已完成 2/5 步 · 等待预算 {budget_pct}% · "
                                  f"已等待 {fmt_duration(elapsed)} / 剩余 {fmt_duration(remaining)}",flush=True)
                        last_report=elapsed
                    time.sleep(min(1,timeout_sec-elapsed))
            finally:
                if proc.poll() is None:
                    stop_acme_process(proc)
            if rc!=0:
                raise Stop(f"可信证书签发失败（返回码 {rc}）。")
        print_step_progress(f"证书签发（{cert_label}）",3,5,"Certbot 已成功退出")
        data=verify_names(live/"fullchain.pem",live/"privkey.pem",names)
        print_step_progress(f"证书签发（{cert_label}）",4,5,"已校验证书链、SAN 与私钥配对")
    except (Stop,OSError,KeyboardInterrupt):
        if dns and not live.exists():
            credential.unlink(missing_ok=True)
        raise
    atomic(record,json.dumps({"names":list(names),"purpose":purpose,"executable":executable,"dns":dns,
                              "webroot":str(webroot) if webroot else "","ipv6":ipv6}))
    print_step_progress(f"证书签发（{cert_label}）",5,5,"证书已签发并登记",done=True)
    return data,"acme:"+name


def stop_acme_process(proc):
    try:
        os.killpg(proc.pid,signal.SIGTERM)
        proc.wait(timeout=5)
    except ProcessLookupError:
        proc.wait()
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid,signal.SIGKILL)
        except ProcessLookupError:
            pass
        proc.wait()


def snapshot_acme_registry():
    reg_dir=ACME/"registry"
    if not reg_dir.is_dir():
        return {}
    return {p:p.read_bytes() for p in sorted(reg_dir.glob("*.json")) if p.is_file() and not p.is_symlink()}


def restore_acme_registry(snap):
    reg_dir=ACME/"registry"
    if not reg_dir.is_dir():
        return
    for p,blob in snap.items():
        atomic(p,blob)


def bind_certificate(source,cert,key,service,domain,local_port,probe="tls"):
    if not source.startswith("acme:"):
        return
    reg_dir=ACME/"registry"
    record=reg_dir/(source[5:]+".json")
    managed=json.loads(record.read_text())
    purpose=managed.get("purpose","")
    targets={"cert":str(cert),"key":str(key),"service":service,"domain":domain,"port":local_port,"probe":probe}
    # Detach superseded renewal records targeting the exact same purpose + service + cert file,
    # while preserving records that still serve other entries (e.g., native IP nodes/subscriptions).
    for other in sorted(reg_dir.glob("*.json")):
        if other==record or other.is_symlink() or not other.is_file():
            continue
        try:
            info=json.loads(other.read_text())
        except (OSError,ValueError):
            # One unrelated registration must not prevent binding the verified certificate.
            continue
        if not isinstance(info,dict):
            continue
        if (info.get("purpose")==purpose and info.get("service")==service and
                info.get("cert")==str(cert)):
            for field in ("cert","key","service","domain","port","probe"):
                info.pop(field,None)
            info["superseded_by"]=source
            atomic(other,json.dumps(info))
    if all(managed.get(k)==v for k,v in targets.items()) and active("viazen-acme.timer"):
        return
    managed.pop("superseded_by",None)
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
    with shell_lock("ACME 证书续期"):
        failures=[]
        for path in sorted((ACME/"registry").glob("*.json")):
            try:
                if path.is_symlink():
                    raise Stop("证书登记文件必须是受管的普通文件。")
                item=json.loads(path.read_text())
                if not isinstance(item,dict):
                    raise Stop("证书登记格式错误。")
                if not item.get("cert") or not active(item["service"]):
                    continue
                if item["purpose"]=="browser-https":
                    try: bp=bp_conf("https")
                    except (Stop,OSError,ValueError):continue
                    d,u=bp_paths("https")
                    if (bp.get("certificate_source")!="acme:"+path.stem or item.get("service")!=u.name or
                        item.get("domain")!=bp.get("host") or item.get("port")!=bp.get("port") or
                        item.get("cert")!=str(d/"cert") or item.get("key")!=str(d/"key")):continue
                if item["purpose"]=="native" and current().get("certificate_source")!="acme:"+path.stem:
                    continue
                if item["purpose"]=="native-admin" and current().get("native_admin",{}).get("certificate_source")!="acme:"+path.stem:
                    continue
                if (item["purpose"]=="panel" and Path(item["cert"]).parent==CERTS/"native-admin" and
                        current().get("native_admin",{}).get("certificate_source")!="acme:"+path.stem):
                    continue
                if item["purpose"]=="store-admin":
                    sa=current().get("store_admin") or {}
                    if (sa.get("certificate_source")!="acme:"+path.stem or
                            sa.get("domain")!=item.get("domain") or
                            item.get("domain") not in (item.get("names") or [])):
                        continue
                if item["purpose"]=="fed-nat":
                    nat=current().get("fed_nat")
                    fs=fed_load()
                    if (not fs or fs.get("superseded_rev") or fs["self_id"] not in fs["members"] or
                            not fed_nat_cfg_valid(nat) or fs["self_id"]!=nat["self_id"] or fs["group_id"]!=nat["group_id"] or nat.get("certificate_source")!="acme:"+path.stem or
                            nat["domain"]!=item.get("domain") or item.get("names")!=[nat["domain"]] or
                            item.get("service")!=FED_NAT_SERVICE or item.get("port")!=nat["port"] or
                            item.get("cert")!=str(BASE/"fed-nat"/"fullchain.pem") or item.get("key")!=str(BASE/"fed-nat"/"privkey.pem")):
                        continue
                if item["purpose"]=="aggregate":
                    pub=(json.loads(SUBSTATE.read_text()).get("publication") if SUBSTATE.is_file() else {}) or {}
                    if (pub.get("certificate_source")!="acme:"+path.stem or
                            pub.get("domain")!=item.get("domain") or
                            item.get("domain") not in (item.get("names") or [])):
                        continue
                if item["purpose"]=="domain":
                    dom_entry=ingress(current(),"domain") or {}
                    if dom_entry.get("host") and item.get("domain")!=dom_entry.get("host"):
                        continue
                cert,key=Path(item["cert"]),Path(item["key"])
                live=ACME/"config/live"/path.stem
                old=[cert.read_bytes(),key.read_bytes()]
                permissions=[p.stat() for p in (cert,key)]
            except (OSError,Stop,ValueError,KeyError,TypeError,AttributeError):
                print("证书续期登记或原证书无法读取，继续检查其他入口",path.name,file=sys.stderr)
                failures.append(path.name)
                continue
            changed=False
            try:
                if item.get("webroot"):
                    check_webroot(item["webroot"],item["names"],ipv6=item.get("ipv6",False))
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
                if item["purpose"]=="native" and (admin:=current().get("remote_panel",{})).get("shared_native") and active("viazen-remote-panel.service"):
                    operation(["systemctl","reload","viazen-remote-panel.service"],name="重载共享 IP 后台证书")
                    for attempt in range(12):
                        try:
                            readiness({"host":admin["domain"]},admin["port"],leaf=cert)
                            break
                        except (OSError,Stop):
                            if attempt==11:
                                raise
                            time.sleep(.25)
                if item["purpose"]=="native" and active("viazen-substore-bridge.service"):
                    operation(["systemctl","restart","viazen-substore-bridge.service"],name="同步同机桥接证书")
                if item["purpose"]=="domain" and current().get("subscription_alias") and active("viazen-subscription-alias.service"):
                    operation(["systemctl","restart","viazen-subscription-alias.service"],name="同步第二域名订阅证书")
                    update=current()
                    check_direct_subscription(alias_subscription(update,update["subscription_alias"],update["client_name"]),
                                              selected_addresses(update))
                for attempt in range(20):
                    try:
                        if item["probe"]=="subscription":
                            state=current()
                            subscription(state,state["client_name"])
                        else:
                            readiness({"host":item["domain"],"probe_loopback":"::1" if item["purpose"]=="browser-https" and bp_conf("https").get("entry_family")=="ipv6" else "127.0.0.1"},item["port"],leaf=cert if item["purpose"] in ("store-admin","fed-nat","browser-https") else None)
                            if item["purpose"]=="fed-nat":
                                fed_nat_local_probe(current()["fed_nat"],fed_load())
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
                    if item["purpose"]=="native" and current().get("remote_panel",{}).get("shared_native") and active("viazen-remote-panel.service"):
                        operation(["systemctl","reload","viazen-remote-panel.service"],check=False)
                    if item["purpose"]=="native" and active("viazen-substore-bridge.service"):
                        operation(["systemctl","restart","viazen-substore-bridge.service"],check=False)
                    if item["purpose"]=="domain" and active("viazen-subscription-alias.service"):
                        operation(["systemctl","restart","viazen-subscription-alias.service"],check=False)
                print("证书续期检查失败，活动证书保留",item["purpose"],file=sys.stderr)
                failures.append(item["purpose"])
        if failures:
            raise Stop("有证书续期未通过。计时器下次将安全重试。")


def certificate(state,dns_token=""):
    names=sorted({state["domain"],sub_host(state)})
    task=state.get("wizard",{})
    data,source=certificate_material(names,"native",edge=state.get("subscription_front")=="cdn",
                    email_hint=task.get("email",""),dns_token=dns_token,automatic=task.get("smart",False),ipv6=ipv6_enabled(state))
    installed=copy_tls(state,*data)
    state["certificate_source"]=source
    return installed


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
    metadata={"sui":SUI_VERSION,"sha256":hashlib.sha256(data).hexdigest(),"state":snapshot}
    for record in sorted(folder.glob("sui-*.json"),reverse=True):
        candidate=record.with_suffix(".db")
        try:
            if any(p.is_symlink() or p.stat().st_uid!=0 or p.stat().st_mode&0o077 for p in (candidate,record)):
                continue
            if json.loads(record.read_text())==metadata and candidate.stat().st_size==len(data) and candidate.read_bytes()==data:
                print("复用已校验的官方备份",candidate)
                return candidate
        except (OSError,ValueError):
            continue
    name=folder/("sui-"+time.strftime("%Y%m%d-%H%M%S")+"-"+secrets.token_hex(2)+".db")
    atomic(name,data)
    atomic(name.with_suffix(".json"),json.dumps(metadata,ensure_ascii=False))
    print("已备份到",name,"其中包含敏感配置，请妥善保管。")
    return name


def seal_project_archive(archive,destination,recipient):
    operation(["openssl","cms","-encrypt","-binary","-aes-256-gcm","-outform","DER",
               "-recip",recipient,"-keyopt","rsa_padding_mode:oaep","-keyopt","rsa_oaep_md:sha256",
               "-in",archive,"-out",destination],name="加密项目恢复包",timeout=180)
    destination.chmod(0o600)


def backup_project(recipient=None):
    import io
    if not confirm("创建加密项目恢复包，私钥由你在 VPS 之外保管"):
        return
    if recipient is None:
        recipient=Path(ask("仅上传 RSA 公钥证书 PEM；输入 VPS 上证书的绝对路径"))
    if not recipient.is_absolute() or not recipient.is_file():
        raise Stop("请提供已核对的公钥证书绝对路径。恢复私钥保存在 VPS 之外。")
    operation(["openssl","x509","-in",recipient,"-noout"],name="核对恢复公钥证书")
    db=official_backup()
    folder=db.parent
    dest=db.with_name(f"{db.stem}-{secrets.token_hex(4)}.tar.gz.cms")
    export_data=None
    files_export_data=None
    sub_db_bytes=None
    sub_db_path=None
    substore_counts=None
    if SUBSTATE.exists():
        sub=json.loads(SUBSTATE.read_text())
        if sub.get("owned"):
            api=SubStore(sub)
            export={key:api.call("/api/"+key) for key in ("subs","collections","tokens")}
            validate_substore_export(export)
            if bridge:=sub.get("bridge"):
                host_label=current().get("label","")
                if bridge.get("source")!="vps-local-"+host_label or not any(row["name"]==bridge["source"] for row in export["subs"]):
                    raise Stop(f"本机受管桥接来源（{bridge.get('source')}）与当前站点标签（{host_label}）不一致，请先修复桥接后再创建恢复包。")
            export_data=json.dumps(export,ensure_ascii=False).encode()
            if len(export_data)>8*1024**2:
                raise Stop("Sub-Store 导出超过可恢复大小，未生成加密项目包。")
            files_rows=api.call("/api/files")
            validate_substore_files_export(files_rows)
            files_export_data=json.dumps(files_rows,ensure_ascii=False).encode()
            if len(files_export_data)>4*1024*1024:
                raise Stop("Sub-Store 文件导出超过 4 MiB 上限，请清理无关大文件后再创建加密恢复包。")
            sub_db=SUBDATA/"sub-store.json"
            if sub_db.exists():
                if sub_db.is_symlink() or not sub_db.is_file():
                    raise Stop("Sub-Store 原始数据文件状态异常，无法安全备份。")
                sub_db_bytes=sub_db.read_bytes()
                if len(sub_db_bytes)>8*1024*1024:
                    raise Stop("Sub-Store 原始数据文件超过 8 MiB 上限，请清理缓存或大文件后再创建加密恢复包。")
                if sub_db.read_bytes()!=sub_db_bytes:
                    raise Stop("备份过程中 Sub-Store 数据发生变化，请稍后重试。")
                sub_db_path=sub_db
            substore_counts={"subs":len(export["subs"]),"collections":len(export["collections"]),"tokens":len(export["tokens"]),"files":len(files_rows)}
    est_bytes=db.stat().st_size+len(export_data or b"")+len(files_export_data or b"")+len(sub_db_bytes or b"")
    if shutil.disk_usage(folder).free<max(64*1024*1024,est_bytes*3):
        raise Stop("磁盘可用空间不足，无法安全生成加密恢复包。")
    with tempfile.TemporaryDirectory(dir=folder) as temp:
        archive=Path(temp)/"recovery.tar.gz"
        manifest_items=[]
        def add_file_member(bundle,src_path,arcname,restore_mode):
            data=src_path.read_bytes()
            bundle.add(src_path,arcname=arcname,recursive=False)
            manifest_items.append({"name":arcname,"size":len(data),"sha256":hashlib.sha256(data).hexdigest(),"mode":restore_mode})
        def add_bytes_member(bundle,arcname,data,mode,restore_mode):
            entry=tarfile.TarInfo(arcname)
            entry.size=len(data)
            entry.mode=mode
            bundle.addfile(entry,io.BytesIO(data))
            manifest_items.append({"name":arcname,"size":len(data),"sha256":hashlib.sha256(data).hexdigest(),"mode":restore_mode})
        with tarfile.open(archive,"w:gz") as bundle:
            for path in (db,db.with_suffix(".json"),SCRIPT):
                if path.is_file():
                    add_file_member(bundle,path,str(path).lstrip("/"),"direct_restore")
            pdir=aggregate_profiles_dir()
            for root in (BASE,CERTS,pdir):
                if not root.exists():
                    continue
                for directory,dirs,files in os.walk(root,followlinks=False):
                    dirs[:]=[d for d in dirs if Path(directory,d)!=folder and not Path(directory,d).is_symlink()]
                    for file in files:
                        item=Path(directory,file)
                        if item.is_symlink() and not item.resolve().is_relative_to(root):
                            raise Stop("恢复包遇到指向项目外部的链接，请单独备份。")
                        if item.is_file() and not file.endswith(".lock"):
                            rmode="regenerate" if (root==pdir or item.name=="nginx.conf") else "direct_restore"
                            add_file_member(bundle,item,str(item).lstrip("/"),rmode)
            if sub_db_bytes is not None and sub_db_path is not None:
                add_bytes_member(bundle,str(sub_db_path).lstrip("/"),sub_db_bytes,0o600,"emergency_reference_only")
            units=("viazen-acme.service","viazen-acme.timer","viazen-aggregate.service","viazen-federation.service","viazen-fed-nat.service","viazen-guard.service","viazen-remote-panel.service","viazen-subscription-alias.service","viazen-substore-admin.service","viazen-substore-bridge.service","viazen-substore-guard.service","viazen-substore.service","viazen-substore.service.d/61-local-bridge.conf")
            for unit in [SUI_UNIT,SUI_OVERRIDE,*(UNITS/name for name in units),Path("/etc/fail2ban/jail.d/99-viazen-ssh.local"),Path("/etc/viazen-store-auth/users"),Path("/etc/viazen-store-auth/.managed")]:
                if unit.is_file() and not unit.is_symlink():
                    add_file_member(bundle,unit,str(unit).lstrip("/"),"regenerate")
            if export_data is not None:
                add_bytes_member(bundle,"official-substore/sources-and-collections.json",export_data,0o600,"api_restore")
            if files_export_data is not None:
                add_bytes_member(bundle,"official-substore/files.json",files_export_data,0o600,"api_restore")
            manifest_payload=json.dumps({
                "schema":1,
                "viazen_version":VERSION,
                "sui_version":SUI_VERSION,
                "substore_counts":substore_counts,
                "items":manifest_items,
            },ensure_ascii=False).encode()
            m_entry=tarfile.TarInfo("viazen-backup-manifest.json")
            m_entry.size=len(manifest_payload)
            m_entry.mode=0o600
            bundle.addfile(m_entry,io.BytesIO(manifest_payload))
        with tarfile.open(archive,"r:gz") as verify_tf:
            verify_tf.getmembers()
        archive.chmod(0o600)
        sealed=Path(temp)/"recovery.tar.gz.cms"
        seal_project_archive(archive,sealed,recipient)
        with sealed.open("rb") as stream:
            digest=sha256_stream(stream).hexdigest()
        sealed.replace(dest)
        atomic(dest.with_name(dest.name+".sha256"),digest+"  "+dest.name+"\n")
    print("加密恢复包",dest,"。在 VPS 之外保存并核对 SHA-256。恢复前在可信设备解密，再用菜单 11 → 7。")
    return dest


def restore(state):
    if state.get("fed_nat"):
        raise Stop("请先通过 05→14→11 退役 NAT 联邦入口，再执行旧式数据库恢复。")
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
    if meta["sui"]!=SUI_VERSION or not ready or candidate.get("admin_locked") or candidate.get("staged") or sub_host(candidate)!=sub_host(state) or any(candidate.get(k)!=state.get(k) for k in ("version","address","address6","domain","panel_port","sub_port","sub_path","panel_path","certificate_source","client_name","ip_light")):
        raise Stop("只支持版本、地址、域名、证书来源及端口一致的已就绪备份。")
    if candidate.get("native_admin")!=state.get("native_admin"):
        raise Stop("备份的原生后台模式与当前不同。先从菜单 04 切回对应模式。")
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
            if ipv6_enabled(candidate):
                subscription(candidate,candidate["client_name"],connect_address=candidate.get("address6") or candidate["address"])
        else:
            for item in candidate.get("access",{}).values():
                transports=("tcp","udp") if item["transport"]=="both" else (item["transport"],)
                if any((t,item["port"]) not in listeners() for t in transports):
                    raise Stop("轻量节点恢复后缺少相应监听。")
        if state.get("nat_ipv4", {}).get("enabled") and not candidate.get("nat_ipv4"):
            candidate["nat_ipv4"] = json.loads(json.dumps(state["nat_ipv4"]))
        refresh_guard(candidate)
        save(candidate)
    except (Stop,OSError):
        print("恢复未完成验证，相关端口仍受保护。恢复前的备份位于",safety)
        raise
    print("官方恢复通过入站和当前模式的本机复查。公网需另测。")


def recovery_member(bundle,name,limit,*,optional=False):
    entries=[item for item in bundle.getmembers() if item.name==name]
    if not entries and optional:
        return None
    if len(entries)!=1 or not entries[0].isfile() or not 0<entries[0].size<=limit:
        raise Stop("恢复包缺少唯一且有效的必要文件。")
    with bundle.extractfile(entries[0]) as stream:
        return stream.read()


def recovery_network(source,addresses):
    old=selected_addresses(source)
    new=selected_addresses(addresses)
    if tuple(ipaddress.ip_address(item).version for item in old)!=tuple(ipaddress.ip_address(item).version for item in new):
        raise Stop("自动跨机恢复需要目标使用相同的地址族组合。")
    if source.get("ingress") or source.get("subscription_nets") or source.get("subscription_alias"):
        raise Stop("此包含独立节点入口或 CDN 订阅，请先安排对应服务与 TLS 的专项迁移。")
    if not source.get("public") or source.get("staged") or source.get("admin_locked") or not source.get("plan"):
        raise Stop("恢复包必须来自订阅已就绪、无未完成批次的固定版本。")
    access=source.get("access",{})
    if access.keys()!=source["plan"].keys() or any(node["role"]!="direct" or node["port"]!=source["plan"][tag]
                                                     for tag,node in access.items()):
        raise Stop("包内的节点与受管端口不一致，保留目标状态。")
    migrated={**source,**addresses}
    if cfg:=migrated.pop("fed_nat",None):
        if not fed_nat_cfg_valid(cfg):
            raise Stop("归档中的独立 NAT 联邦记录无效。")
        if cfg["added_nat_port"]:
            n=json.loads(json.dumps(migrated.get("nat_ipv4") or {}))
            n["tcp"]=[v for v in n.get("tcp",[]) if v!=cfg["port"]]
            if n.get("tcp") or n.get("udp"): migrated["nat_ipv4"]=n
            else: migrated.pop("nat_ipv4",None)
        print("跨机恢复不继承旧服务商 NAT 端口授权；请在新主机独立确认映射并准备 NAT 联邦入口。")
    if migrated.pop("tsubasa",None):
        print("Tsubasa 独立服务不跨机复制，恢复后从菜单 13 重新部署并配对。")
    for item in ("strict_firewall","port_rules","native_admin","remote_panel","store_admin","strict_trial","wizard"):
        migrated.pop(item,None)
    if ip_identity(source["domain"]):
        if source["domain"]!=old[0] or sub_host(source)!=old[0]:
            raise Stop("无域名包的原生地址与记录不一致。")
        migrated.update(domain=new[0],subscription_domain=new[0])
    else:
        if zone:=source.get("zone"):
            migrated["server_identity"]=server_identity(zone)
        for name in {source["domain"],sub_host(source)}:
            verify_direct_dns(host(name),new)
    verify_ipv6_plan(migrated)
    return migrated


def adapt_restored_database(path,source,target):
    database_integrity(path)
    try:
        with contextlib.closing(sqlite3.connect(path)) as db, db:
            rows=db.execute("SELECT tag,enable,addrs,options FROM inbounds").fetchall()
            active_tags={tag for tag,enabled,_,_ in rows if enabled}
            if active_tags!=set(source["plan"]):
                raise Stop("数据库存在计划外入站或缺少受管节点，应从官方面板核对。")
            old=source["domain"]
            new=target["domain"]
            for tag,enabled,raw,options in rows:
                if not enabled:
                    continue
                listener=json.loads(options)
                published=json.loads(raw)
                if (listener.get("listen")!=direct_listen(source) or listener.get("listen_port")!=source["plan"][tag]
                        or published!=[{"server":old,"server_port":source["plan"][tag]}]):
                    raise Stop("入站监听或发布端点与源机受管配置不一致。")
                if new!=old:
                    published[0]["server"]=new
                    db.execute("UPDATE inbounds SET addrs=? WHERE tag=?",(json.dumps(published),tag))
            if new!=old:
                for key,raw in db.execute("SELECT id,client FROM tls").fetchall():
                    settings=json.loads(raw) if raw else {}
                    if settings.get("server_name")==old:
                        settings["server_name"]=new
                        db.execute("UPDATE tls SET client=? WHERE id=?",(json.dumps(settings),key))
            config={"webListen":"127.0.0.1","webDomain":"","webCertFile":"","webKeyFile":"",
                    "webPort":str(target["panel_port"]),"webPath":"/"+target["panel_path"]+"/",
                    "subDomain":sub_host(target),"subListen":direct_listen(target),"subPort":str(target["sub_port"]),
                    "subPath":"/"+target["sub_path"]+"/","subCertFile":str(CERTS/"fullchain.pem"),
                    "subKeyFile":str(CERTS/"privkey.pem")}
            for key,value in config.items():
                if not db.execute("UPDATE settings SET value=? WHERE key=?",(value,key)).rowcount:
                    db.execute("INSERT INTO settings(key,value) VALUES (?,?)",(key,value))
    except (sqlite3.Error,TypeError,KeyError,ValueError) as error:
        raise Stop("固定版数据库配置与恢复记录不一致。") from error
    database_integrity(path)


def replace_recovery_database(path):
    account=pwd.getpwnam(ACCOUNT)
    for suffix in ("-wal","-shm","-journal"):
        (DB/("s-ui.db"+suffix)).unlink(missing_ok=True)
    live=DB/"s-ui.db"
    atomic(live,path.read_bytes())
    os.chown(live,account.pw_uid,account.pw_gid)


def rollback_project_restore():
    folder=BASE/"portable-recovery"
    target=json.loads((folder/"target.json").read_text())
    initial=folder/"initial-admin"
    database_integrity(folder/"old.db")
    operation(["systemctl","stop","s-ui.service"])
    if (folder/"substore.json").exists():
        for name in (FED_SERVICE,"viazen-aggregate.service","viazen-substore-bridge.service","viazen-substore.service"):
            operation(["systemctl","disable","--now",name],check=False)
        for path in (UNITS/FED_SERVICE,UNITS/"viazen-aggregate.service",UNITS/"viazen-substore-bridge.service",
                     UNITS/"viazen-substore.service.d/61-local-bridge.conf",FEDSTATE):
            path.unlink(missing_ok=True)
        for item in SUBDATA.iterdir():
            if item.is_file() and not item.is_symlink():
                item.unlink()
        account=pwd.getpwnam(SUBACCOUNT)
        for item in (folder/"store-data").iterdir():
            dest=SUBDATA/item.name
            if dest==share_mihomo_variant_path():
                # This is a ViaZen-owned root marker, not a Sub-Store account file.
                data=item.read_bytes()
                if data not in (b"standard\n",b"chain\n"):
                    raise Stop("恢复检查点的 Mihomo 版本标记无效。")
                atomic(dest,data,0o644)
            else:
                atomic(dest,item.read_bytes())
                os.chown(dest,account.pw_uid,account.pw_gid)
        atomic(BASE/"substore.nft",(folder/"store.nft").read_bytes())
        atomic(SUBSTATE,(folder/"substore.json").read_bytes())
        for dirname in ("aggregate","substore-bridge"):
            if (BASE/dirname).is_dir():
                shutil.rmtree(BASE/dirname)
        operation(["systemctl","daemon-reload"])
        operation(["systemctl","reload","viazen-substore-guard.service"])
        operation(["systemctl","enable","--now","viazen-substore.service"])
    replace_recovery_database(folder/"old.db")
    if initial.exists():
        atomic(BASE/"initial-admin",initial.read_bytes())
    else:
        (BASE/"initial-admin").unlink(missing_ok=True)
    for name in ("fullchain.pem","privkey.pem"):
        (CERTS/name).unlink(missing_ok=True)
    if CERTS.is_dir():
        CERTS.rmdir()
    save(target)
    operation(["systemctl","start","s-ui.service"])
    refresh_guard(target)
    sui_probe(target,(SUI_VERSION,CORE_VERSION))
    shutil.rmtree(folder)
    print("已回退到目标机原初始化状态。")


def snapshot_restore_target(target):
    folder=BASE/"portable-recovery"
    with tempfile.TemporaryDirectory(dir=BASE,prefix=".portable-") as temp:
        saved=Path(temp)/"checkpoint"
        saved.mkdir(mode=0o700)
        storage_backup(saved)
        atomic(saved/"target.json",json.dumps(target))
        if (BASE/"initial-admin").exists():
            atomic(saved/"initial-admin",(BASE/"initial-admin").read_bytes())
        if SUBSTATE.exists():
            atomic(saved/"substore.json",SUBSTATE.read_bytes())
            atomic(saved/"store.nft",(BASE/"substore.nft").read_bytes())
            account=pwd.getpwnam(SUBACCOUNT)
            for item in SUBDATA.iterdir():
                if item==share_mihomo_variant_path():
                    # upgrade-entry writes this exact root-owned format selector.
                    # Permit only this known file and its two canonical values.
                    with os.fdopen(os.open(item,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK),"rb") as stream:
                        info=os.fstat(stream.fileno())
                        if (info.st_mode&0o170000)!=0o100000 or info.st_uid!=0 or info.st_mode&0o777!=0o644 or info.st_size not in (6,9):
                            raise Stop("目标的 Mihomo 版本标记权限或类型异常。")
                        data=stream.read(10)
                        if data not in (b"standard\n",b"chain\n"):
                            raise Stop("目标的 Mihomo 版本标记值异常。")
                    atomic(saved/"store-data"/item.name,data)
                    continue
                if item.is_symlink() or not item.is_file() or item.stat().st_uid!=account.pw_uid or item.stat().st_size>4*1024**2:
                    raise Stop("目标的空聚合数据目录出现未识别的内容。")
                atomic(saved/"store-data"/item.name,item.read_bytes())
            (saved/"store-data").mkdir(exist_ok=True)
        saved.rename(folder)
    return folder


def restore_substore_tokens(api,exported,restored_subs,restored_cols,restored_files=()):
    raw_tokens=exported.get("tokens",[])
    now_ms=int(time.time()*1000)
    expected=[]
    excluded={"createdAt","mode","exp","expiresIn","expiresValue","expiresUnit","count","usedCount"}
    def integer(value):
        if isinstance(value,str) and re.fullmatch(r"[0-9]{1,16}",value):
            value=int(value)
        return value if type(value) is int and 0<=value<2**53 else -1

    for row in reversed(raw_tokens):
        kind,name,tok=row["type"],row["name"],row["token"]
        if name not in (restored_subs if kind=="sub" else restored_cols if kind=="col" else restored_files if kind=="file" else ()):
            continue
        mode=row.get("mode")
        options={}
        if mode=="count":
            total=integer(row.get("count"))
            used=integer(row["usedCount"] if row.get("usedCount") is not None else 0)
            # The native API cannot recreate a token with both independent limits.
            if not 0<=used<total or row.get("exp") is not None:
                continue
            options.update(mode="count",count=total,usedCount=used)
        elif row.get("exp") is not None:
            exp=integer(row["exp"])
            if mode not in (None,"datetime","duration") or exp<=now_ms or exp<1000000000000:
                continue
            # A finite duration must keep its original deadline, not restart at restore time.
            options.update(mode="datetime",exp=exp)
        elif mode in (None,"duration") and row.get("expiresUnit")=="lifetime" and row.get("expiresIn") is None:
            options.update(mode="duration",expiresUnit="lifetime")
        elif mode is not None or any(row.get(k) is not None for k in excluded-{"createdAt"}):
            continue
        payload={k:v for k,v in row.items() if k not in excluded}
        res=api.call("/api/token","POST",{"payload":payload,"options":options})
        if not isinstance(res,dict) or res.get("token")!=tok:
            raise Stop("恢复的 Sub-Store 官方分享 Token 与原记录不一致。")
        expected.append(((kind,name,tok),{**payload,**options}))
    if expected:
        live={(t.get("type"),t.get("name"),t.get("token")):t for t in api.call("/api/tokens")}
        for identity,fields in expected:
            actual=live.get(identity,{})
            if (any(actual.get(k)!=v for k,v in fields.items()) or
                    any(actual.get(k)!=fields.get(k) for k in excluded-{"createdAt"})):
                raise Stop("恢复后的 Sub-Store 官方分享 Token 未通过官方回读校验。")
    return len(expected),len(raw_tokens)-len(expected)


def restore_aggregate(store,exported,publication,state,certificate,exported_files=None):
    api=SubStore(store)
    api.wait_until_ready()
    source=publication.get("bridge",{}).get("source")
    for row in exported["subs"]:
        if row["name"]==source:
            substore_local_bridge(store,api,planned_port=publication["bridge"]["port"],source_record=row)
        else:
            api.call("/api/subs","POST",row)
        actual=api.call("/api/sub/"+urllib.parse.quote(row["name"],safe=""))
        if (actual.get("process")!=row.get("process") or actual.get("source")!=row.get("source") or
                (row["name"]!=source and (actual.get("url") or "")!=(row.get("url") or "")) or
                (row.get("source")=="local" and actual.get("content")!=row.get("content"))):
            raise Stop("恢复的聚合来源未通过回读。")
    for row in reversed(exported["collections"]):
        api.call("/api/collections","POST",row)
        actual=api.call("/api/collection/"+urllib.parse.quote(row["name"],safe=""))
        if any(actual.get(key)!=row.get(key) for key in ("subscriptions","process","ignoreFailedRemoteSub")):
            raise Stop("恢复的集合、处理规则或故障策略未通过回读。")
    restored_files=set()
    if exported_files:
        custom_rows=[row for row in exported_files if not _is_viazen_managed_router_file(row,row.get("name"))]
        for row in custom_rows:
            api.call("/api/files","POST",row)
        live_files={r.get("name"):r for r in (api.call("/api/files") or []) if isinstance(r,dict) and r.get("name")}
        for row in custom_rows:
            fname=row["name"]
            actual=live_files.get(fname)
            if not isinstance(actual,dict) or any(actual.get(k)!=row.get(k) for k in ("source","type","content","process")):
                raise Stop(f"恢复的 Sub-Store 自定义文件（{fname}）未通过回读校验。")
            restored_files.add(fname)
    restored_names={row["name"] for row in exported["subs"]}
    restored_cols={row["name"] for row in exported["collections"]}
    for field, names in (("fed_managed_sources", restored_names), ("fed_managed_collections", restored_cols)):
        if field in publication:
            store[field] = sorted(set(publication[field]) & names)
    if "fed_managed_collections" in store:
        store["fed_source_owners"] = {name: mid for name, mid in publication.get("fed_source_owners", {}).items()
                                      if name in restored_names}
        store["fed_publish_pending"] = True
        atomic(SUBSTATE, json.dumps(store))
    token_result=restore_substore_tokens(api,exported,restored_names,restored_cols,restored_files)
    managed_sources=[name for name in (publication.get("managed_vps_sources") or []) if name in restored_names]
    if managed_sources:
        cur_store=json.loads(SUBSTATE.read_text()) if SUBSTATE.is_file() else dict(store)
        cur_store["managed_vps_sources"]=sorted(set(cur_store.get("managed_vps_sources") or [])|set(managed_sources))
        atomic(SUBSTATE,json.dumps(cur_store))
        store["managed_vps_sources"]=cur_store["managed_vps_sources"]
    if published:=publication.get("publication"):
        records=published["collections"]
        enabled=[name for name,item in records.items() if item["enabled"]]
        if enabled:
            plan={"collection":enabled[0],"host":published["domain"],"port":published["port"],
                  "address":state["address"],"email":"",
                  "mihomo_variant":normalize_mihomo_variant(published.get("mihomo_variant"),"standard")}
            if state.get("address6"):
                plan["address6"]=state["address6"]
            substore_publish(store,api,plan=plan,recovery=(published,certificate))
            live=json.loads(SUBSTATE.read_text())["publication"]
            for name in enabled:
                if live["collections"][name]["secret"]!=records[name]["secret"]:
                    raise Stop("恢复后的聚合发布凭据不一致。")
                check_direct_subscription(aggregate_url(live,name,"uri"),selected_addresses(state))
                check_direct_subscription(aggregate_url(live,name,"mihomo"),selected_addresses(state),
                                          mihomo_variant=normalize_mihomo_variant(live.get("mihomo_variant"),"standard"))
                check_direct_subscription(aggregate_url(live,name,"mihomo-standard"),selected_addresses(state),mihomo_variant="standard")
                check_direct_subscription(aggregate_url(live,name,"mihomo-chain"),selected_addresses(state),mihomo_variant="chain")
    elif publication.get("mihomo_variant") in ("standard","chain"):
        v_rest=publication["mihomo_variant"]
        cur_store=json.loads(SUBSTATE.read_text()) if SUBSTATE.is_file() else dict(store)
        cur_store["mihomo_variant"]=v_rest
        atomic(SUBSTATE,json.dumps(cur_store))
        store["mihomo_variant"]=v_rest
        sync_share_mihomo_variant(v_rest)
    return token_result,len(restored_files)


def restore_project():
    require_root()
    folder=BASE/"portable-recovery"
    if folder.is_dir():
        if confirm("发现未结束的跨机恢复，回退到该目标机的初始化检查点？"):
            rollback_project_restore()
        return
    archive=Path(ask("私有恢复包的绝对路径"))
    expected=ask("从可信位置取得的恢复包 SHA-256").lower()
    if not archive.is_absolute() or not re.fullmatch(r"[a-f0-9]{64}",expected):
        raise Stop("恢复包路径或 SHA-256 格式不正确。")
    descriptor=os.open(archive,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK)
    with os.fdopen(descriptor,"rb") as stream, tempfile.TemporaryDirectory(prefix="viazen-portable-") as temporary:
        mode=os.fstat(stream.fileno())
        if (mode.st_mode&0o170000)!=0o100000 or mode.st_uid!=0 or mode.st_mode&0o077 or not 0<mode.st_size<=256*1024**2:
            raise Stop("恢复包必须是受 root 私有权限保护的普通文件。")
        if sha256_stream(stream).hexdigest()!=expected:
            raise Stop("恢复包 SHA-256 不一致。")
        stream.seek(0)
        try:
            with tarfile.open(fileobj=stream,mode="r:gz") as bundle:
                restore_project_bundle(bundle,Path(temporary))
        except (tarfile.TarError,KeyError,TypeError) as error:
            raise Stop("恢复包格式或配置结构无法识别。") from error


def restore_target(source):
    print("源机地址","、".join(selected_addresses(source)),"。域名须已指向选定目标。")
    addresses=plan_addresses(source.get("zone",""))
    target=recovery_network(source,addresses)
    target.update(phase="已部署",staged=[])
    return target


def restore_certificate(bundle,work,location,names,purpose):
    cert=work/(purpose+".pem")
    key=work/(purpose+".key")
    for field,dest in (("fullchain.pem",cert),("privkey.pem",key)):
        atomic(dest,recovery_member(bundle,str(location/field).lstrip("/"),128*1024))
    try:
        data=verify_names(cert,key,names)
    except Stop:
        print("包内证书对以下目标身份不可用：","、".join(names))
        data=verify_names(Path(ask("为目标准备的可信证书完整链")),Path(ask("匹配的私钥文件")),names)
    return data,"import"


def validate_substore_files_export(files):
    if not isinstance(files,list) or len(files)>200:
        raise Stop("Sub-Store 文件导出格式或数量超出恢复范围。")
    names=[]
    for row in files:
        if not isinstance(row,dict):
            raise Stop("Sub-Store 文件导出记录结构无效。")
        name=row.get("name")
        if not isinstance(name,str) or name in ("",".","..") or re.search(r"[/\\\x00-\x1f\x7f]",name):
            raise Stop("Sub-Store 文件导出名称不适用自动恢复。")
        names.append(name)
    if len(set(names))!=len(names):
        raise Stop("Sub-Store 文件导出存在重复名称。")


def validate_substore_export(exported):
    if not isinstance(exported,dict):
        raise Stop("Sub-Store 导出格式无效。")
    for field in ("subs","collections"):
        rows=exported.get(field)
        if not isinstance(rows,list) or len(rows)>200:
            raise Stop("聚合来源或集合的记录格式或数量超出恢复范围。")
        names=[row.get("name") if isinstance(row,dict) else None for row in rows]
        if any(not isinstance(name,str) or name in ("", ".", "..") or re.search(r"[/\\\x00-\x1f\x7f]",name) for name in names):
            raise Stop("聚合来源或集合的标识不适用自动恢复。")
        if len(set(names))!=len(names):
            raise Stop("聚合来源或集合存在重复标识。")
    if "tokens" in exported:
        tokens=exported["tokens"]
        if not isinstance(tokens,list) or len(tokens)>500:
            raise Stop("聚合官方分享 Token 记录格式或数量超出恢复范围。")
        seen=set()
        for row in tokens:
            if not isinstance(row,dict):
                raise Stop("聚合官方分享 Token 记录结构无效。")
            kind,name,tok=row.get("type"),row.get("name"),row.get("token")
            if (kind not in ("sub","col","file") or not isinstance(name,str) or not name or
                    not isinstance(tok,str) or not 1<=len(tok)<=128 or
                    re.search(r"[\s\x00-\x1f\x7f]",tok) or (kind,name,tok) in seen):
                raise Stop("聚合官方分享 Token 记录不合规或存在重复。")
            seen.add((kind,name,tok))


def prepare_restored_aggregate(bundle,work,state,store,exported,staged):
    validate_substore_export(exported)
    if bridge:=store.get("bridge"):
        if bridge["source"]!="vps-local-"+state["label"] or not any(row["name"]==bridge["source"] for row in exported["subs"]):
            raise Stop("包内缺少已登记的受管聚合桥接来源。")
        port(str(bridge["port"]))
    publication=store.get("publication")
    if not publication:
        return None
    if publication.get("origin_nets"):
        raise Stop("橙云聚合恢复需要独立回源授权与验证。")
    domain=publication["domain"]
    if ip_identity(domain):
        domain=state["address"]
        publication["domain"]=domain
    else:
        verify_direct_dns(host(domain),selected_addresses(state))
    records=publication["collections"]
    names={row["name"] for row in exported["collections"]}
    if not records.keys()<=names or any(not SUB_SLUG.fullmatch(name) or
                                       not re.fullmatch(r"[A-Za-z0-9_-]{32,96}",item.get("secret",""))
                                       or type(item.get("enabled")) is not bool for name,item in records.items()):
        raise Stop("受管聚合发布的集合身份或授权记录不一致。")
    staged["staged"].append(port(str(publication["port"])))
    return restore_certificate(bundle,work,BASE/"aggregate",[domain],"aggregate")


def check_restore_target(original,staged,publication):
    firewall_conflict()
    if CERTS.exists() or (BASE/"aggregate").exists() or (BASE/"substore-bridge").exists():
        raise Stop("目标已有证书或聚合发布配置，请使用专用空目标。")
    ports=[staged["panel_port"],staged["sub_port"],*staged["staged"]]
    if publication:
        ports.append(publication["port"])
        if publication.get("bridge"):
            ports.append(publication["bridge"]["port"])
    if any(type(p) is not int or not 1024<=p<=65535 for p in ports) or len(ports)!=len(set(ports)):
        raise Stop("恢复计划中的端口超出受管范围或互相冲突。")
    occupied=used_ports()
    if original is None:
        require_fresh_install()
    else:
        if original.get("public") or original.get("staged") or original.get("plan") or original.get("admin_locked"):
            raise Stop("目标已有业务或待处理的安装，不能自动覆盖。")
        verify_sui_version()
        try:
            with contextlib.closing(sqlite3.connect((DB/"s-ui.db").as_uri()+"?mode=ro",uri=True)) as db:
                inventory=db.execute("SELECT EXISTS(SELECT 1 FROM inbounds) OR EXISTS(SELECT 1 FROM clients) OR EXISTS(SELECT 1 FROM services)").fetchone()
        except sqlite3.Error as error:
            raise Stop("无法确认目标的官方数据库为空。") from error
        if inventory!=(0,):
            raise Stop("目标面板已存在入站、用户或服务，保留原数据。")
        inventory=listeners()
        for number in (original["panel_port"],original["sub_port"]):
            sockets=[item for (proto,p),items in inventory.items() if p==number for item in items]
            if sockets and all('"sui"' in owner for _,owner in sockets):
                occupied.discard(number)
    if SUBSTATE.exists():
        sub=json.loads(SUBSTATE.read_text())
        if not publication or not sub.get("owned") or sub["port"]!=publication["port"]:
            raise Stop("目标已有独立聚合配置，保留原服务。")
        substore_health(sub)
        if not listeners().get(("udp",sub["port"])):
            occupied.discard(sub["port"])
    if occupied.intersection(ports):
        raise Stop("目标的 SSH 或其他应用占用恢复端口，未写入配置。")
    for name in (FED_SERVICE,"viazen-aggregate.service","viazen-substore-bridge.service","viazen-substore.service.d/61-local-bridge.conf"):
        if (UNITS/name).exists():
            raise Stop("目标已有独立聚合、桥接或联合同步服务。")


def restore_project_bundle(bundle,work):
    if STATE.is_file() and json.loads(STATE.read_text()).get("fed_nat"):
        raise Stop("先退役现有 NAT 联邦入口，再执行跨机恢复，避免覆盖现存授权。")
    items=bundle.getmembers()
    raw_manifest=recovery_member(bundle,"viazen-backup-manifest.json",2*1024*1024,optional=True)
    if raw_manifest is not None:
        manifest=json.loads(raw_manifest)
        if not isinstance(manifest,dict) or manifest.get("schema")!=1 or not isinstance(manifest.get("items"),list):
            raise Stop("恢复包清单格式无效。")
        for m_item in manifest["items"]:
            m_name=m_item.get("name")
            m_data=recovery_member(bundle,m_name,64*1024**2)
            if len(m_data)!=m_item.get("size") or hashlib.sha256(m_data).hexdigest()!=m_item.get("sha256"):
                raise Stop(f"恢复包成员校验失败：{m_name}")
    root=str(BASE/"backups").lstrip("/")
    records=[item.name for item in items if re.fullmatch(re.escape(root)+r"/sui-[0-9]{8}-[0-9]{6}-[a-f0-9]{4}\.json",item.name)]
    if len(records)!=1:
        raise Stop("恢复包必须包含唯一的 ViaZen 官方数据库备份记录。")
    metadata=json.loads(recovery_member(bundle,records[0],1024**2))
    source=metadata["state"]
    database=recovery_member(bundle,records[0][:-5]+".db",64*1024**2)
    if metadata.get("sui")!=SUI_VERSION or source.get("version")!=VERSION or hashlib.sha256(database).hexdigest()!=metadata.get("sha256"):
        raise Stop("恢复包数据库的版本或完整性不符。")
    target=restore_target(source)
    staged={**target,"staged":sorted(set(target["plan"].values())),"phase":"跨机恢复待复查","public":False}
    candidate=work/"candidate.db"
    atomic(candidate,database)
    adapt_restored_database(candidate,source,target)
    certificate=restore_certificate(bundle,work,CERTS,sorted({target["domain"],sub_host(target)}),"native")
    saved_store=recovery_member(bundle,str(SUBSTATE).lstrip("/"),1024**2,optional=True)
    publication=json.loads(saved_store) if saved_store else None
    saved_fed=recovery_member(bundle,str(FEDSTATE).lstrip("/"),1024**2,optional=True)
    fed_restore=None
    deferred_fed={}
    if saved_fed:
        saved_identity=json.loads(saved_fed)
        if not publication:
            raise Stop("联合备份缺少受管聚合资料，已停止恢复。")
        if saved_identity.get("schema")==FED_SCHEMA and confirm("已停用原实例，向在线成员核验后恢复原联合身份"):
            try:
                fed_restore=fed_recovery_roster(saved_identity)
            except FedPeersUnreachable as exc:
                print(exc)
                if not confirm("未能连接在线成员，无法核实现行撤销状态。是否改为仅恢复本机业务、隔离旧联合来源并稍后重新建组或登记"):
                    raise
                print("已切换为安全隔离模式：仅恢复本机业务，随后在菜单 05 → 14 重新建组或使用新邀请登记。")
        else:
            if not confirm("无法确认原联合身份。仅恢复本机业务，隔离旧联合来源，随后使用新邀请登记"):
                return
            print("联合身份需由现行成员重新授权。旧节点凭据如已外泄，请在源机轮换。")
    exported,exported_files,aggregate_tls=None,None,None
    if publication:
        if not publication.get("owned"):
            raise Stop("外部管理的聚合实例须由原管理员迁移。")
        exported=json.loads(recovery_member(bundle,"official-substore/sources-and-collections.json",8*1024**2))
        raw_files=recovery_member(bundle,"official-substore/files.json",4*1024*1024,optional=True)
        if raw_files is not None:
            exported_files=json.loads(raw_files)
            validate_substore_files_export(exported_files)
        if saved_fed:
            fed_filter_recovery(publication, exported, saved_identity, fed_restore, deferred=deferred_fed)
        aggregate_tls=prepare_restored_aggregate(bundle,work,target,publication,exported,staged)
    original=current() if STATE.exists() else None
    check_restore_target(original,staged,publication)
    print("目标地址","、".join(selected_addresses(target)),"，保留原订阅身份，管理后台回到 SSH 回环。")
    if source.get("certificate_source","").startswith("acme:"):
        print("源机为自动续期。请在目标重新登记证书续期和对应授权。")
    if not confirm("在独立目标机恢复受管配置，保留当前 SSH 与其他系统规则"):
        return
    if original is None:
        options={key:target[key] for key in ("address","address6","domain","subscription_domain","label","zone") if key in target}
        original=install(options,restore_ports=(target["panel_port"],target["sub_port"]))
    if publication and not SUBSTATE.exists():
        substore_install(planned_port=publication["port"])
    prepared_store=json.loads(SUBSTATE.read_text()) if publication else None
    if prepared_store:
        api=SubStore(prepared_store)
        if prepared_store.get("bridge") or prepared_store.get("publication") or api.call("/api/subs") or api.call("/api/collections") or api.call("/api/tokens") or api.call("/api/files"):
            raise Stop("自动跨机恢复只使用空的本机受管聚合实例。")
    checkpoint=snapshot_restore_target(original)
    token_result=(0,0)
    restored_file_count=0
    try:
        refresh_guard(staged)
        save(staged)
        operation(["systemctl","stop","s-ui.service"])
        replace_recovery_database(candidate)
        copy_tls(staged,*certificate[0])
        (BASE/"initial-admin").unlink(missing_ok=True)
        initial=recovery_member(bundle,str(BASE/"initial-admin").lstrip("/"),4096,optional=True)
        if initial:
            atomic(BASE/"initial-admin",initial)
        operation(["systemctl","start","s-ui.service"])
        sui_probe(staged,(SUI_VERSION,CORE_VERSION))
        panel=Panel(staged,use_initial=True)
        nodes=[panel.inbound(row["id"]) for row in panel.rows("inbounds") if row["tag"] in target["plan"]]
        if {node["tag"]:node.get("listen_port") for node in nodes}!=target["plan"]:
            raise Stop("恢复后的官方入站与目标端口不一致。")
        actual=listeners()
        if any((protocol,node["port"]) not in actual for node in target["access"].values()
               for protocol in ("tcp","udp") if node["transport"] in (protocol,"both")):
            raise Stop("恢复后的节点未实际监听所需协议。")
        identifier=native_client(panel,{**staged,"public":True})
        verify_subscriptions(staged,panel,identifier,nodes)
        if target.get("xray_client"):
            check_uri_body(subscription(staged,target["xray_client"]))
        if prepared_store:
            token_result,restored_file_count=restore_aggregate(prepared_store,exported,publication,staged,aggregate_tls,exported_files=exported_files)
            if fed_restore:
                extra_tokens=fed_activate_recovery(fed_restore,target,json.loads(SUBSTATE.read_text()),deferred=deferred_fed)
                if isinstance(extra_tokens,tuple):
                    token_result=(token_result[0]+extra_tokens[0],token_result[1]+extra_tokens[1])
        target["certificate_source"]=certificate[1]
        refresh_guard(target)
        save(target)
    except (Stop,OSError,ValueError,KeyError,TypeError,KeyboardInterrupt):
        rollback_project_restore()
        raise
    shutil.rmtree(checkpoint)
    if fed_restore:
        try:
            synced=fed_sync_now(force_reconcile=True,timeout=8)
            print(f"联合身份已恢复，已尝试同步。登记成员 {len(synced['members'])}，永久移除记录 {len(synced['removed'])}。请在联合诊断查看对端状态。")
        except (Stop,OSError,ValueError) as exc:
            print(f"联合聚合状态已恢复，待对端可达后自动同步（当前提示：{exc}）。")
    print("跨机恢复通过官方对象、节点及受信订阅读回。请从实际客户端验收。")
    if restored_file_count:
        print(f"已通过受支持 API 恢复 {restored_file_count} 个 Sub-Store 自定义文件。")
    if any(token_result):
        restored,skipped=token_result
        print(f"官方来源和集合的分享 Token 已恢复 {restored} 条，跳过失效或无法安全还原的 {skipped} 条。")
        print("要沿用原 /share/ 地址，请用菜单 05 → 10 恢复同一 HTTPS 域名和端口，再从客户端验证。")

def renew_check(state):
    cert=CERTS/"fullchain.pem"
    key=CERTS/"privkey.pem"
    base_tls(state,cert,key)
    mode=state.get("certificate_source","")
    if mode=="import":
        print("当前使用导入的证书。请在到期前按原签发方式更新。")
    else:
        timer="viazen-acme.timer" if mode.startswith("acme:") else "certbot.timer"
        if mode.startswith("acme:"):
            registered=(ACME/"registry"/(mode[5:]+".json")).is_file()
            print("ViaZen ACME 续期登记", "已找到" if registered else "未找到")
        print(timer,"活动" if active(timer) else "未活动，请检查")
        fields=output(["systemctl","show",timer,"-p","LastTriggerUSec","-p","NextElapseUSecRealtime"],check=False)
        for line in fields.splitlines():
            key,_,value=line.partition("=")
            if key in ("LastTriggerUSec","NextElapseUSecRealtime"):
                print("最近触发" if key=="LastTriggerUSec" else "下次计划",value or "未记录")
        result=output(["systemctl","show",timer.replace(".timer",".service"),"-p","Result","--value"],check=False)
        if result and "LastTriggerUSec=" in fields:
            print("服务最近结果字段",result,"· 是否已签发新证书需核对实际证书生效记录")
    print("当前证书身份、剩余有效期、信任链和私钥均通过检查。")


def validate_reality_target(name,state):
    if name==state["domain"]:
        raise Stop("Reality 握手目标须是已获准单独使用的 TLS 站点。")
    addresses=dns_addresses(name)
    if not addresses:
        raise Stop("本机 DNS 未解析到 Reality 握手目标。")
    own={state.get("address"),state.get("address6")}
    blocked_nets=tuple(map(ipaddress.ip_network,BOUNDARY))
    for address in addresses:
        ip=ipaddress.ip_address(address)
        if address in own or not ip.is_global or ip.is_multicast or any(ip in net for net in blocked_nets):
            raise Stop("Reality 握手目标必须解析为公网地址。")
    config=ssl.create_default_context()
    config.minimum_version=ssl.TLSVersion.TLSv1_3
    config.set_alpn_protocols(["h2"])
    outcomes=set()
    deadline=time.monotonic()+15
    for address in sorted(addresses):
        delay=min(5,deadline-time.monotonic())
        if delay<=0:
            break
        try:
            with socket.create_connection((address,443),timeout=delay) as raw:
                with config.wrap_socket(raw,server_hostname=name) as channel:
                    if channel.selected_alpn_protocol()=="h2":
                        return
                    outcomes.add("目标未协商 HTTP/2")
        except ssl.SSLCertVerificationError:
            outcomes.add("目标证书链或 SNI 身份校验失败")
        except ssl.SSLError:
            outcomes.add("TLS 1.3 握手失败")
        except OSError:
            outcomes.add("无法连接目标 TCP 443")
    raise Stop("Reality 目标未通过预检："+"、".join(sorted(outcomes) or ["检测超时"])+"。可更换获授权的目标后续接。")


def saved_reality_candidates():
    try:
        source=private_record(BASE/"reality-candidates.json")
        data=json.loads(source) if source is not None else []
        if isinstance(data,list) and all(isinstance(name,str) for name in data):
            return list(dict.fromkeys(host(name) for name in data))[:20]
    except (OSError,ValueError,Stop):
        print("已保存候选读取失败，请核对私有文件或手工填写获授权的目标。")
    return []


def parse_reality_source(data):
    if len(data)>REALITY_SOURCE_LIMIT:
        raise ValueError("REALITY resource is too large")
    lines=data.decode("utf-8").splitlines()
    starts=[i for i,line in enumerate(lines) if re.match(r"[ \t]*domains\b",line)]
    if len(starts)!=1 or lines[starts[0]].strip()!="domains=(":
        raise ValueError("unrecognized REALITY resource format")
    names=set()
    for line in lines[starts[0]+1:]:
        row=line.strip()
        if row==")":
            if not names:
                raise ValueError("empty REALITY resource")
            return sorted(names)
        if not row or row.startswith("#"):
            continue
        if not re.fullmatch(r'"[A-Za-z0-9.-]+"(?:[ \t]+"[A-Za-z0-9.-]+")*',row):
            raise ValueError("invalid REALITY resource entry")
        for name in re.findall(r'"([A-Za-z0-9.-]+)"',row):
            name=name.lower().removesuffix(".")
            if not HOST_RE.fullmatch(name):
                raise ValueError("invalid REALITY resource hostname")
            names.add(name)
        if len(names)>128:
            raise ValueError("too many REALITY resource entries")
    raise ValueError("incomplete REALITY resource")


def fetch_reality_source():
    result=operation(["curl","--disable","--silent","--show-error","--fail","--noproxy","*",
                      "--proto","=https","--connect-timeout","4","--max-time","10",
                      "--max-filesize",str(REALITY_SOURCE_LIMIT),"--limit-rate","16K","--write-out","%{http_code}",
                      "--",REALITY_SOURCE],name="同步 REALITY 候选资料",timeout=12)
    if result.stdout[-3:]!=b"200":
        raise Stop("REALITY 候选资料需要来自固定 HTTPS 来源的 HTTP 200 响应。")
    data=result.stdout[:-3]
    return parse_reality_source(data)


def reality_list_hash(names):
    return hashlib.sha256("".join(name+"\n" for name in names).encode("ascii")).hexdigest()


def read_reality_record(path,now):
    try:
        source=private_record(path,limit=REALITY_SOURCE_LIMIT)
        if source is None:
            return None
        record=json.loads(source)
        names=record["names"]
        synced=record["synced_at"]
        if (set(record)!={"source","synced_at","names","sha256"} or record["source"]!=REALITY_SOURCE
                or type(synced) is not int or not 0<synced<=now or not isinstance(names,list)
                or not 1<=len(names)<=128 or any(not isinstance(n,str) or not HOST_RE.fullmatch(n) for n in names)
                or names!=sorted(set(names)) or record["sha256"]!=reality_list_hash(names)):
            return None
        return record
    except (OSError,ValueError,KeyError,TypeError):
        return None


def reality_candidates():
    cache=BASE/"reality-upstream.json"
    now=int(time.time())
    cached=read_reality_record(cache,now)
    source="内置参考与本机动态缓存"
    if not cached or now-cached["synced_at"]>=REALITY_CACHE_TTL:
        try:
            names=fetch_reality_source()
        except (Stop,ValueError):
            if not cached:
                return list(REALITY_CANDIDATES),"发行版内置参考（同步失败）",None
            source="内置参考与最近有效动态缓存（同步失败）"
        else:
            cached={"source":REALITY_SOURCE,"synced_at":int(time.time()),"names":names,
                    "sha256":reality_list_hash(names)}
            source="内置参考与本次上游同步"
            try:
                atomic(cache,json.dumps(cached)+"\n")
            except OSError:
                print("本次候选获取成功，请检查本机私有缓存写入权限或磁盘空间。")
    return sorted(set(REALITY_CANDIDATES).union(cached["names"])),source,cached["synced_at"]


def show_reality_candidates():
    names,source,synced=reality_candidates()
    stamp=time.strftime("%Y-%m-%d %H:%M:%S UTC",time.gmtime(synced)) if synced else "内置资料核对日期 "+REALITY_SNAPSHOT_DATE
    print(f"REALITY 候选资料 · {source} · {stamp} · {len(names)} 项。获授权后才由当前 VPS 检测。")
    for index,name in enumerate(names,1):
        print(index,name)
    return names


def reality_candidate_menu(state):
    show_reality_candidates()
    saved=saved_reality_candidates()
    for index,name in enumerate(saved,1):
        print(index,name,"已保存，由使用者确认授权")
    if current_target:=state.get("wizard",{}).get("reality_target"):
        print("当前计划选用",current_target)
    else:
        print("已部署节点的实际握手目标以 S-UI 的 TLS 模板为准。")
    action=menu_choice("1 添加候选；2 编辑候选；3 删除候选；4 检查候选；0 返回",range(5),0)
    if action=="0":
        return
    if action in ("2","3","4"):
        if not saved:
            raise Stop("没有用户已保存的候选。")
        index=int(menu_choice("候选编号",range(1,len(saved)+1)))-1
        if action=="4":
            validate_reality_target(saved[index],state)
            print(saved[index],"通过 TLS 1.3 证书身份校验和 HTTP/2 握手。")
            return
    if action=="3":
        if not confirm("仅从候选资料删除 "+saved[index]+"，原入站不变"):
            return
        saved.pop(index)
    else:
        name=host(ask("输入已获授权的 TLS 站点",saved[index] if action=="2" else None))
        if not confirm("已取得站点使用授权并保存至本机私有候选列表"):
            return
        validate_reality_target(name,state)
        if action=="2":
            saved[index]=name
        elif len(saved)>=20 and name not in saved:
            raise Stop("本机最多保存 20 个候选，请先删除不用的资料。")
        else:
            saved.append(name)
    atomic(BASE/"reality-candidates.json",json.dumps(list(dict.fromkeys(saved)))+"\n")
    print("候选资料已更新。运行中的入站配置保持原样。")


def choose_reality_target(state,previous=None,*,allow_pending=False):
    if previous:
        try:
            validate_reality_target(previous,state)
        except Stop as error:
            print(previous,error)
            if not allow_pending:
                raise
        else:
            measured=time.strftime("%Y-%m-%d %H:%M:%S UTC",time.gmtime())
            print("复用已验证的 Reality 目标",previous,"· 本机复检通过",measured)
            return previous
    names=show_reality_candidates()
    saved=saved_reality_candidates()
    default=",".join(saved[:5]) or None
    if saved:
        print("用户已保存候选", "、".join(saved),"· 回车复检前五项")
    value=ask("Reality：输入获授权域名或候选编号（逗号分隔，最多五个）；0 跳过待续接",default)
    if value in ("", "0"):
        if allow_pending:
            print("Reality 保留待续接，其他已选协议继续。")
            return ""
        raise Stop("Reality 尚缺获授权的握手目标。")
    entries=value.split(",")
    if len(entries)>5:
        if not allow_pending:
            raise Stop("每次最多验证五个目标。")
        print("每次最多验证五个目标。REALITY 保留待续接。")
        return ""
    choices={str(i):name for i,name in enumerate(names,1)}
    try:
        names=list(dict.fromkeys(choices[entry.strip()] if entry.strip() in choices else host(entry)
                                 for entry in entries))
    except Stop as exc:
        if not allow_pending:
            raise
        print(exc,"REALITY 保留待续接。")
        return ""
    new_names=[name for name in names if name not in saved]
    if new_names and not confirm("已获准使用 Reality 目标 "+"、".join(new_names)):
        if allow_pending:
            print("Reality 目标未获确认，保留待续接。")
            return ""
        raise Stop("Reality 目标未获确认。")
    eligible=[]
    for name in names:
        started=time.monotonic()
        try:
            validate_reality_target(name,state)
        except Stop as error:
            print(name,error)
        else:
            eligible.append(name)
            elapsed=round((time.monotonic()-started)*1000)
            measured=time.strftime("%Y-%m-%d %H:%M:%S UTC",time.gmtime())
            print(f"{len(eligible)} {name}：{measured} 本机 TLS 1.3 与 HTTP/2 预检通过，耗时 {elapsed} ms")
    if not eligible:
        if allow_pending:
            print("没有通过检测的 Reality 目标，保留待续接。")
            return ""
        raise Stop("候选均未通过。请修正授权目标后继续。")
    print("按输入顺序推荐首个通过项。此结果只表示服务器到握手目标的检查。")
    selection=menu_choice("选用已通过预检的候选编号",range(1,len(eligible)+1),1) if len(eligible)>1 else "1"
    chosen=eligible.pop(int(selection)-1)
    if chosen not in saved or any(name not in saved for name in eligible):
        if confirm("保存本次已获授权并通过检测的候选，供下次选用"):
            options=list(dict.fromkeys([chosen,*eligible,*saved]))
            if len(options)>20:
                print("候选列表已满。可从 11 → 8 维护后保存。")
            else:
                atomic(BASE/"reality-candidates.json",json.dumps(options)+"\n")
    return chosen


def mode_selection(ip_mode=False):
    recommended=SMART_IP if ip_mode else SMART_DOMAIN
    light=IP_LIGHT if ip_mode else LIGHT
    legacy=IP_CANDIDATES if ip_mode else LOCAL_TESTED
    print(f"1 当前推荐 {len(recommended)} 种  2 历史轻量 {len(light)} 种  3 全部兼容  4 自定义  5 历史兼容 {len(legacy)} 种")
    choice=ask("方案",1)
    if choice=="1":
        return edit_modes([(k,1) for k in recommended],ip_mode)
    if choice=="3":
        return edit_modes([(k,1) for k in ALL_COMPATIBLE if not ip_mode or k in IP_CANDIDATES],ip_mode)
    if choice=="2":
        return edit_modes([(k,1) for k in light],ip_mode)
    if choice=="5":
        return edit_modes([(k,1) for k in legacy],ip_mode)
    if choice!="4":
        raise Stop("无效方案。")
    return edit_modes([],ip_mode)


def smart_protocol_selection(ip_mode,ip_light,extensions=None):
    for color,title,note in (
        ("32","[1] 智能推荐（日常主力 · TCP＋UDP）","域名通用推荐 5 项直连，第 6 项 Tsubasa 弱网隧道可选（需 Hysteria2 和独立客户端）。"),
        ("34","[2] 进阶兼容（经典兼容 · 备用）","多设备或路由器按需加选。"),
        ("33","[3] 完全部署（完整协议 · 专项扩展）","预选本环境可部署组合，按需删选；以下计划确认后才启用。"),
        ("","[4] 自定义部署（自由选择）","自行选择协议、数量和增强功能，端口在计划中核对。"),
    ):
        print(terminal_style(title,color))
        print("  "+terminal_style(note,"90"))
    tier=menu_choice("智能部署阶梯",range(1,5),1)
    if ip_light:
        print("轻量公网 IP：仅 Reality 或 SS2022；完成可信证书后可升级 HTTPS。")
        modes=IP_LIGHT if tier!="4" else ()
        return tier,edit_modes([(key,1) for key in modes],True,allowed=IP_LIGHT,add_choices=True)
    recommended=SMART_IP if ip_mode else SMART_DOMAIN
    print("推荐使用 TCP 与 UDP；WS 和 gRPC 可按客户端用途加入，CDN 另选。")
    if not ip_mode and tier in ("1","2") and ask("目标客户端：1 通用；2 仅 v2rayNG 常规订阅",1)=="2":
        recommended=tuple(key for key in recommended if key not in ("anytls","naive"))
        print("v2rayNG 常规订阅预选已排除 AnyTLS 和 Naive；可输入 +ws 补充 VLESS WebSocket + TLS。")
    modes={"1":recommended,"2":(*recommended,"trojan"),"3":ALL_COMPATIBLE,"4":()}[tier]
    selected=edit_modes([(key,1) for key in modes if not ip_mode or key in IP_CANDIDATES],ip_mode,add_choices=True)
    if (extensions is not None and tier=="1" and recommended==SMART_DOMAIN
            and "hy2" in dict(selected)):
        if p:=tsubasa_prompt():
            extensions["tsubasa"]=p
    return tier,selected


def terminal_style(text, color):
    if color and sys.stdout.isatty() and os.environ.get("TERM") not in (None,"","dumb") and "NO_COLOR" not in os.environ:
        return f"\033[{color}m{text}\033[0m"
    return text


def print_protocol(code, *, role="direct", prefix="", detail=""):
    title=NAMES[code][0]
    label,note=protocol_usage(code,role)
    if role=="cdn":
        title="CDN "+title
    elif role=="tunnel":
        title="Tunnel "+title
    print(f"{prefix}{title}【{label}】{detail}")
    print("  "+terminal_style(note,"90"))


def protocol_usage(code,role="direct"):
    if role=="cdn":
        return ("CDN兼容" if code=="trojan-ws" else "CDN备用","需 CDN 和回源实际可用，效果取决于网络。")
    if role=="tunnel":
        return "隧道备用","依赖现有连接器及客户端支持。"
    return PROTOCOL_USAGE[code]


def edit_modes(default,ip_mode,*,allowed=None,add_choices=False):
    if default:
        print("预选", "、".join(NAMES[key][0] for key,_ in default))
    for key in NAMES:
        if (not ip_mode or key in IP_CANDIDATES) and (allowed is None or key in allowed):
            print_protocol(key,prefix=key+" ")
    example="reality,ss2022*2" if allowed is not None else "hy2,tuic,ws*2"
    suffix="；回车采用上述预选" if default else ""
    if add_choices and default:
        suffix+="；以 + 开头在预选上增加或调整，例如 +ws*2"
    value=ask(f"按逗号选择，如 {example}"+suffix)
    if add_choices and default and value.startswith("+"):
        choices=dict(default)
        choices.update(parse_modes(value[1:],ip_mode))
        value=""
        default=list(choices.items())
    modes=parse_modes(value,ip_mode) if value or not default else default
    if allowed is not None and any(key not in allowed for key,_ in modes):
        raise Stop("无证书轻量入口仅支持 Reality 和 Shadowsocks 2022，请重新选择。")
    return modes


def parse_modes(value,ip_mode):
    requested=value.split(",")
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


def node_label(code):
    return {"ws":"VLESS-WS","reality-grpc":"REALITY-GRPC","trojan-ws":"TROJAN-WS",
            "tls-vision":"VLESS-TLS-VISION","vless-grpc":"VLESS-GRPC"}.get(code,code.upper())


CN_NAMING_MARKER = "// VIAZEN_CN_DISPLAY_NAMES_V1"
CN_DEFAULT_PURPOSE = {
    "reality": "主力",
    "tls-vision": "备用",
    "hy2": "高速",
    "tuic": "高速",
    "anytls": "备用",
    "naive": "备用",
    "ws": "备用",
    "trojan": "备用",
    "trojan-ws": "备用",
    "reality-grpc": "备用",
    "vless-grpc": "备用",
    "ss2022": "日常",
}
CN_PROTOCOL_SHORT = {
    "reality": "REALITY",
    "tls-vision": "TLS",
    "anytls": "AnyTLS",
    "hy2": "HY2",
    "ws": "WS",
    "trojan": "Trojan",
    "trojan-ws": "Trojan-WS",
    "tuic": "TUIC",
    "naive": "Naive",
    "reality-grpc": "REALITY-gRPC",
    "vless-grpc": "gRPC",
    "ss2022": "SS2022",
}
CN_SAFE_PURPOSES = ("主力", "日常", "备用", "高速", "家宽", "直连", "专线", "流媒", "优化", "桥接")
_CN_CONFLICT_FRONT_WORDS = ("前置", "中转", "跳板", "入口")
_CN_CONFLICT_EXIT_WORDS = ("落地", "转发", "出口")



# RC.16.1: optional presentation metadata; all old modes/empty legacy configs are unchanged.
CN_COMPACT_PURPOSE = {
    "reality":"主力", "tls-vision":"主备", "hy2":"下载", "anytls":"直备",
    "naive":"备用", "trojan":"兼容", "ws":"兼备", "reality-grpc":"传备",
    "vless-grpc":"H2备", "trojan-ws":"经典备", "tuic":"交互", "ss2022":"专用",
}
CN_COMPACT_PROTO = {**CN_PROTOCOL_SHORT, "reality-grpc":"gRPC-R", "vless-grpc":"gRPC-T"}
def _route_opts(cfg):
    route = cfg.get("route_label", "")
    style = cfg.get("purpose_style", "legacy")
    if not isinstance(route,str) or (route and not re.fullmatch(r"[A-Za-z0-9\u4e00-\u9fff]{1,12}",route)):
        raise Stop("线路/机房标签须留空或使用 1 至 12 个中文、字母、数字，不含空格或标点。")
    if style not in ("legacy","full","compact"):
        raise Stop("未知的用途名称样式，未应用。")
    if route and (re.search(ROUTING_INFO_EXCLUDE, route) or any(w in route for w in _CN_CONFLICT_FRONT_WORDS + _CN_CONFLICT_EXIT_WORDS)):
        raise Stop("该标签会触发分流过滤或链式角色识别，请换用实际线路/机房代号。")
    return route, style

def _route_dialog(cfg):
    curr, style = _route_opts(cfg)
    r = ask("可选线路/机房标签（如 GIA、NTT、IIJ、HiNet6、DC2；不确定留空，输入 - 清除）",curr)
    cfg["route_label"] = "" if r=="-" else r
    cfg["purpose_style"] = {"1":"full","2":"compact"}[menu_choice(
        "用途名称：1 内置完整用途（主力日常、主力备用、大流量下载、直连备用等）；2 功能简称（主力、主备、下载、直备等）", (1,2), "2" if style=="compact" else "1")]
    _route_opts(cfg)
    return cfg

def _known_cn_identity(tag, info, cfg, old_cfg, label):
    role = (info or {}).get("role","direct")
    known = (old_cfg.get("source_ids") or {}).get(tag)
    if isinstance(known,list) and len(known)==3 and known[0] in NAMES and known[1] in ("direct","cdn","tunnel") and type(known[2]) is int and 1<=known[2]<=99:
        return tuple(known)
    # Match exact historical S-UI tag / frozen Chinese protocol suffix. Never guess "reality"
    # from a generic VLESS inbound; gRPC/TLS/WS are otherwise indistinguishable.
    tech = tag.split("】",1)[1].strip() if tag.startswith("【") and "】" in tag else tag
    reverse = {}
    for code in NAMES:
        for token in (code, node_label(code), CN_PROTOCOL_SHORT[code], CN_COMPACT_PROTO[code]):
            reverse[token.upper()] = code
    for value in (tech, *(k for k,v in (old_cfg.get("map") or {}).items() if v==tag and k!=tag)):
        hit = re.search(r"-(\d{2})$",value)
        if not hit or not 1<=int(hit[1])<=99: continue
        stem=value[:hit.start()].upper()
        for token in sorted(reverse,key=len,reverse=True):
            if stem.endswith("-"+token):
                base=stem[:-(len(token)+1)]
                role_in="cdn" if base.endswith("-CDN") else ("tunnel" if base.endswith("-TUNNEL") else role)
                if base.endswith("-CDN") or base.endswith("-TUNNEL"):
                    base=base.rsplit("-",1)[0]
                # Recover Chinese names via old source-to-display mappings rather than guessing from suffixes.
                if base in {str(label).upper(), "VIAZEN-"+str(label).upper()}:
                    number=int(hit[1])
                    if value==tag and tag in (old_cfg.get("map") or {}) and not ((old_cfg.get("overrides") or {}).get(tag) or {}).get("custom_name"):
                        older=re.search(r"-(\d{2})$",str(old_cfg["map"][tag]))
                        if older and 1<=int(older[1])<=99: number=int(older[1])
                    return reverse[token],role_in,number
    return None

def _route_map(state,cfg,source_tags=None):
    route,style=_route_opts(cfg)
    country=validate_cn_country(cfg["country"]); city=validate_cn_city(cfg["city"]); no=validate_cn_server_no(cfg["server_no"])
    access=state.get("access") or {}; old=state.get("cn_naming") or {}; overrides=cfg.get("overrides") or {}
    tags=list(source_tags) if source_tags is not None else sorted(access)
    result={}; ids={}
    for tag in tags:
        identity=_known_cn_identity(tag,access.get(tag),cfg,old,state.get("label",""))
        ov=overrides.get(tag) or {}
        if identity:
            code,role,num=identity; ids[tag]=list(identity)
        legacy_manual=(state.get("node_titles") or {})
        pinned=tag if tag in legacy_manual.values() else legacy_manual.get(tag)
        if not ov.get("custom_name") and pinned:
            ov={**ov,"custom_name":pinned}
        if ov.get("custom_name"):
            name=ov["custom_name"]
            if not isinstance(name,str) or not (1<=len(name)<=80) or re.search(r"[\x00-\x1f\x7f]",name):
                raise Stop("完整自定义名须为 1 至 80 个可显示字符，未应用。")
        elif not identity:
            # Private/custom historical names are opaque; preserve rather than relabel incorrectly.
            name=tag
        else:
            name=format_cn_node_name(country,city,no,code,num,role=role,
                purpose=ov.get("purpose") or cfg.get("default_purpose") or None,route_label=route,purpose_style=style)
            if check_cn_node_name_rc4_compat(name,country):
                raise Stop("自动名称会触发地区/链式/公告过滤，请更换标签、城市或用途："+name)
        if name in result.values() or (name in tags and name!=tag):
            raise Stop("节点显示名重复或与其他原始节点同名，未应用："+name)
        result[tag]=name
    _previous_cn_aliases(old,result)
    return result,ids

def _previous_cn_aliases(previous,current_map):
    # One generation of exact source/display references, scoped to this managed feed.
    # Never assign a retired alias to another node silently.
    if not previous.get("enabled"): return {}
    destinations={v:k for k,v in current_map.items()}
    aliases={}
    for k,v in (previous.get("map") or {}).items():
        src=k if k in current_map else (v if v in current_map else None)
        if not src: continue
        for alias in (k,v):
            if alias in current_map and alias!=src or alias in destinations and destinations[alias]!=src:
                raise Stop("新名称占用了另一节点的旧别名，未应用："+alias)
            if alias!=current_map[src] and alias not in current_map:
                if alias in aliases and aliases[alias]!=src:
                    raise Stop("历史别名不唯一，未应用："+alias)
                aliases[alias]=src
    return aliases

def _cn_export_map(cn):
    base=cn.get("map") or {}
    return {**{alias:base[src] for alias,src in (cn.get("previous_aliases") or {}).items()
               if src in base and alias not in base and alias not in base.values()},**base}


def guess_cn_server_defaults(state):
    label = str(state.get("label") or "").strip().lower()
    m = re.match(r"^([a-z]{2,4})(?:[-_]?[a-z]+)?[-_]?([0-9]{1,2})?$", label)
    if m:
        cc = m.group(1).upper()
        num = f"{int(m.group(2)):02d}" if m.group(2) else "01"
        return cc, "", num
    return "US", "", "01"


def validate_cn_country(raw):
    cc = str(raw or "").strip().upper()
    if not re.fullmatch(r"[A-Z]{2,4}", cc):
        raise Stop("国家或地区代码须为 2 至 4 位大写英文字母（如 US、JP、SG、HK、TW、GB、DE）。")
    return cc


def validate_cn_city(raw):
    city = str(raw or "").strip()
    if not city or len(city) > 20 or re.search(r"[\s/#\[\]【】\x00-\x1f\x7f]", city):
        raise Stop("中文城市名称须为 1 至 20 个字符，不能包含空格、斜杠、#、方括号或控制字符。")
    return city


def validate_cn_server_no(raw):
    s = str(raw or "").strip()
    if not re.fullmatch(r"[0-9]{1,2}", s) or not (1 <= int(s) <= 99):
        raise Stop("服务器编号须为 1 至 99 的数字（将自动格式化为两位数字，如 01）。")
    return f"{int(s):02d}"


def validate_cn_purpose(raw):
    p = str(raw or "").strip()
    if not p or len(p) > 12 or re.search(r"[\s/#\[\]【】\x00-\x1f\x7f]", p):
        raise Stop("用途名称须为 1 至 12 个字符，不能包含空格、斜杠、#、方括号或控制字符。")
    return p


def check_cn_node_name_rc4_compat(name, country_code=""):
    warnings = []
    if re.search(CHAIN_COPY_ANY_RE, name):
        warnings.append("包含【共享】/【独立A】/【独立B】链式前缀，可能被识别为链式副本。")
    if re.search(ROUTING_INFO_EXCLUDE, name):
        warnings.append("命中机场公告过滤词，可能被分流规则过滤。")
    if any(w in name for w in _CN_CONFLICT_FRONT_WORDS):
        warnings.append("包含“前置/中转/跳板/入口”关键词，RC4 会将其排除出国家地区自动测速组（建议改用“直连”或“桥接”）。")
    if any(w in name for w in _CN_CONFLICT_EXIT_WORDS):
        warnings.append("包含“落地/转发/出口”关键词，可能导致节点同时进入“🌍 其他地区”（建议改用“家宽”、“专线”或“流媒”）。")
    matched_regions = [
        r_name for r_name, r_pat, _ in ROUTING_REGIONS
        if re.search(r_pat, name) and not ((excl := routing_region_exclude_pattern(r_name)) and re.search(excl, name))
    ]
    if len(matched_regions) > 1:
        warnings.append(f"同时命中多个国家地区（{', '.join(matched_regions)}），可能被归入“🌍 其他地区”。")
    return warnings


def _cn_default_purpose(code, number=1, role="direct", default_purpose=""):
    if default_purpose:
        return default_purpose
    if role == "cdn":
        return "备用"
    if role == "tunnel":
        return "备用"
    if code == "reality" and int(number) >= 2:
        return "日常"
    return CN_DEFAULT_PURPOSE.get(code, "备用")


def format_cn_node_name(country, city, server_no, code, number, *, role="direct", purpose=None, route_label="", purpose_style="legacy"):
    route_label, purpose_style = _route_opts({"route_label":route_label,"purpose_style":purpose_style})
    proto = (CN_COMPACT_PROTO if purpose_style=="compact" else CN_PROTOCOL_SHORT).get(code, node_label(code))
    if role == "cdn":
        proto = "CDN-" + proto
    elif role == "tunnel":
        proto = "Tunnel-" + proto
    use_p = validate_cn_purpose(purpose) if purpose else _cn_default_purpose(code, number, role)
    if purpose_style=="full" and not purpose:
        use_p = PROTOCOL_USAGE.get(code,("备用协议",""))[0]
    elif purpose_style=="compact" and not purpose:
        use_p = ({"cdn":"加速","tunnel":"隧道"}.get(role)
                 or ("日常" if code=="reality" and int(number)>1 else CN_COMPACT_PURPOSE.get(code,"备用")))
    route_part = "-"+route_label if route_label else ""
    return f"{use_p}-{country}-{city}{server_no}{route_part}-{proto}-{int(number):02d}"


def infer_node_code_role_num(tag, access_info=None, state_label=""):
    base = str(tag or "").strip()
    if base.startswith("【") and "】" in base:
        base = base.split("】", 1)[1].strip()
    role = (access_info or {}).get("role") or "direct"
    m_tech = re.match(r"^[A-Za-z0-9_-]+?-(?:(CDN|TUNNEL)-)?([A-Z0-9-]+)-([0-9]{2})$", base)
    if m_tech:
        r_pref, proto_s, num_s = m_tech.group(1), m_tech.group(2), m_tech.group(3)
        if r_pref:
            role = r_pref.lower()
        rev_map = {node_label(c): c for c in NAMES}
        rev_map.update({v.upper(): k for k, v in CN_PROTOCOL_SHORT.items()})
        code = rev_map.get(proto_s.upper())
        if code:
            return code, role, int(num_s)
    m_leg = re.match(r"^viazen-[a-z0-9-]+-(?:(cdn|tunnel)-)?([a-z0-9-]+)-([0-9]{2})$", base, re.I)
    if m_leg:
        if m_leg.group(1):
            role = m_leg.group(1).lower()
        code = m_leg.group(2).lower()
        if code in NAMES:
            return code, role, int(m_leg.group(3))
    t_kind = str((access_info or {}).get("type") or "").lower()
    fallback_code = {"vless": "reality", "hysteria2": "hy2", "shadowsocks": "ss2022"}.get(t_kind, t_kind if t_kind in NAMES else "reality")
    return fallback_code, role, 1


def build_cn_display_map(state, cfg, source_tags=None):
    route,style = _route_opts(cfg)
    if route or style in ("full","compact") or (state.get("cn_naming") or {}).get("source_ids"):
        return _route_map(state,cfg,source_tags)[0]
    country = validate_cn_country(cfg["country"])
    city = validate_cn_city(cfg["city"])
    server_no = validate_cn_server_no(cfg["server_no"])
    def_purpose = validate_cn_purpose(cfg["default_purpose"]) if cfg.get("default_purpose") else ""
    overrides = dict(cfg.get("overrides") or {})
    existing_map = dict(cfg.get("map") or {})
    access = state.get("access") or {}
    tags = list(source_tags) if source_tags is not None else sorted(access.keys())
    used_nums = {}
    new_map = {}
    # Pass 1: preserve existing mapped node numbers stably (never renumber on add/delete)
    for t in tags:
        if t in existing_map:
            m_num = re.search(r"-([0-9]{2})$", existing_map[t])
            code, role, num = infer_node_code_role_num(t, access.get(t), state.get("label", ""))
            if m_num:
                num = int(m_num.group(1))
            used_nums.setdefault((code, role), set()).add(num)
    for t in tags:
        info = access.get(t)
        code, role, num = infer_node_code_role_num(t, info, state.get("label", ""))
        if t in existing_map and (m_num := re.search(r"-([0-9]{2})$", existing_map[t])):
            num = int(m_num.group(1))
        else:
            taken = used_nums.setdefault((code, role), set())
            if num in taken:
                num = (max(taken) + 1) if taken else 1
            taken.add(num)
        ov = overrides.get(t) or {}
        if ov.get("custom_name"):
            cand = str(ov["custom_name"]).strip()
        else:
            purpose = ov.get("purpose") or (def_purpose or None)
            cand = format_cn_node_name(country, city, server_no, code, num, role=role, purpose=purpose)
        if cand in new_map.values():
            bump = num + 1
            while True:
                cand_try = format_cn_node_name(country, city, server_no, code, bump, role=role, purpose=ov.get("purpose") or (def_purpose or None))
                if cand_try not in new_map.values():
                    cand = cand_try
                    break
                bump += 1
        new_map[t] = cand
    return new_map


def build_substore_cn_rename_operator(cn_map):
    clean = {str(k): str(v) for k, v in (cn_map or {}).items() if str(k) and str(v) and str(k) != str(v)}
    js = (
        f"{CN_NAMING_MARKER}\n"
        f"const VIAZEN_CN_MAP = {json.dumps(clean, ensure_ascii=False)};\n"
        """function operator(proxies) {
    if (!Array.isArray(proxies)) return proxies;
    return proxies.map(p => {
        if (!p || typeof p !== 'object') return p;
        const nm = String(p.name || '');
        const hasName = Object.prototype.hasOwnProperty.call(VIAZEN_CN_MAP, nm);
        const dp = p['dialer-proxy'] ? String(p['dialer-proxy']) : '';
        const hasDp = dp && Object.prototype.hasOwnProperty.call(VIAZEN_CN_MAP, dp);
        if (!hasName && !hasDp) return p;
        const out = { ...p };
        if (hasName) out.name = VIAZEN_CN_MAP[nm];
        if (hasDp) out['dialer-proxy'] = VIAZEN_CN_MAP[dp];
        return out;
    });
}
"""
    )
    return {"type": "Script Operator", "args": {"mode": "script", "content": js}}


def _is_cn_rename_operator(item):
    return (
        isinstance(item, dict)
        and item.get("type") == "Script Operator"
        and CN_NAMING_MARKER in str((item.get("args") or {}).get("content") or "")
    )


def cn_rename_operator_for_state(state):
    cn = (state or {}).get("cn_naming") or {}
    if not cn.get("enabled"):
        return None
    cn_map = {str(k): str(v) for k, v in _cn_export_map(cn).items() if str(k) and str(v) and str(k) != str(v)}
    if not cn_map:
        return None
    return build_substore_cn_rename_operator(cn_map)


def apply_cn_display_names_to_uri_body(content, host_state):
    cn = (host_state or {}).get("cn_naming") or {}
    if not cn.get("enabled"):
        return content
    cn_map = _cn_export_map(cn)
    if not cn_map:
        return content
    out_lines = []
    for ln in str(content or "").splitlines():
        if "://" in ln and "#" in ln:
            base, frag = ln.rsplit("#", 1)
            decoded = urllib.parse.unquote(frag)
            if decoded in cn_map:
                ln = base + "#" + urllib.parse.quote(cn_map[decoded], safe="")
        out_lines.append(ln)
    return "\n".join(out_lines)


def sync_substore_cn_operator(sub, api, state):
    bridge_name = (sub.get("bridge") or {}).get("source") or ("vps-local-" + state["label"])
    path = "/api/sub/" + urllib.parse.quote(bridge_name, safe="")
    before = api.call(path)
    orig_proc = list(before.get("process") or [])
    cleaned = [op for op in orig_proc if not _is_cn_rename_operator(op)]
    op = cn_rename_operator_for_state(state)
    desired = [*cleaned, op] if op else cleaned
    if desired == orig_proc:
        return orig_proc, False
    api.call(path, "PATCH", {"process": desired})
    actual = api.call(path)
    if actual.get("process") != desired:
        raise Stop(f"同机来源 {bridge_name} 中文显示名称映射未通过官方回读。")
    return orig_proc, True


def apply_cn_display_names(state, new_cn_cfg, *, sub_state=None, api=None):
    old_state = json.loads(json.dumps(state))
    updated_map = build_cn_display_map(state, new_cn_cfg)
    new_cfg = {**new_cn_cfg, "enabled": True, "map": updated_map}
    if new_cfg.get("route_label") or new_cfg.get("purpose_style") in ("full","compact") or (state.get("cn_naming") or {}).get("source_ids"):
        new_cfg["source_ids"] = _route_map(state,new_cfg)[1]
        new_cfg["previous_aliases"] = _previous_cn_aliases(state.get("cn_naming") or {},updated_map)
        if updated_map==(state.get("cn_naming") or {}).get("map"):
            new_cfg["previous_aliases"].update((state.get("cn_naming") or {}).get("previous_aliases") or {})
    new_state = {**state, "node_naming": "cn_city", "cn_naming": new_cfg}
    sub = sub_state if sub_state is not None else (json.loads(SUBSTATE.read_text()) if SUBSTATE.is_file() else None)
    client = api if api is not None else (SubStore(sub) if sub and sub.get("owned") else None)
    bridge_name = (sub.get("bridge") or {}).get("source") or ("vps-local-" + state["label"]) if sub else None
    orig_proc = None
    patched_sub = False
    save(new_state)
    try:
        if sub and sub.get("owned") and client and (sub.get("bridge") or {}).get("source"):
            orig_proc, patched_sub = sync_substore_cn_operator(sub, client, new_state)
            pub = sub.get("publication") or {}
            enabled_cols = [c for c, rec in (pub.get("collections") or {}).items() if rec.get("enabled")]
            if enabled_cols and active("viazen-aggregate.service"):
                substore_publish(sub, client, batch={"publish": enabled_cols})
        if FEDSTATE.is_file():
            try:
                fed_sync_now(force_reconcile=True, timeout=8)
            except (Stop, OSError, ValueError) as exc:
                print(f"中文显示名称已在本机生效；联合对端同步提示：{exc}")
    except (Stop, OSError, ValueError, http.client.HTTPException, KeyboardInterrupt):
        if patched_sub and client and bridge_name:
            try:
                client.call("/api/sub/" + urllib.parse.quote(bridge_name, safe=""), "PATCH", {"process": orig_proc})
            except (Stop, OSError, ValueError, http.client.HTTPException):
                pass
        save(old_state)
        raise
    return new_state


def restore_original_cn_display_names(state, *, sub_state=None, api=None):
    old_state = json.loads(json.dumps(state))
    prev_naming = (state.get("cn_naming") or {}).get("prev_node_naming") or "scene"
    if prev_naming == "cn_city":
        prev_naming = "scene"
    new_state = {**state, "node_naming": prev_naming}
    if "cn_naming" in new_state:
        new_state["cn_naming"] = {**new_state["cn_naming"], "enabled": False}
    sub = sub_state if sub_state is not None else (json.loads(SUBSTATE.read_text()) if SUBSTATE.is_file() else None)
    client = api if api is not None else (SubStore(sub) if sub and sub.get("owned") else None)
    bridge_name = (sub.get("bridge") or {}).get("source") or ("vps-local-" + state["label"]) if sub else None
    orig_proc = None
    patched_sub = False
    save(new_state)
    try:
        if sub and sub.get("owned") and client and (sub.get("bridge") or {}).get("source"):
            orig_proc, patched_sub = sync_substore_cn_operator(sub, client, new_state)
            pub = sub.get("publication") or {}
            enabled_cols = [c for c, rec in (pub.get("collections") or {}).items() if rec.get("enabled")]
            if enabled_cols and active("viazen-aggregate.service"):
                substore_publish(sub, client, batch={"publish": enabled_cols})
        if FEDSTATE.is_file():
            try:
                fed_sync_now(force_reconcile=True, timeout=8)
            except (Stop, OSError, ValueError) as exc:
                print(f"已恢复原始显示名称；联合对端同步提示：{exc}")
    except (Stop, OSError, ValueError, http.client.HTTPException, KeyboardInterrupt):
        if patched_sub and client and bridge_name:
            try:
                client.call("/api/sub/" + urllib.parse.quote(bridge_name, safe=""), "PATCH", {"process": orig_proc})
            except (Stop, OSError, ValueError, http.client.HTTPException):
                pass
        save(old_state)
        raise
    return new_state


def cn_node_naming_menu(state):
    def _ensure_cfg(cur):
        cn = copy.deepcopy(cur.get("cn_naming") or {})
        if not cn.get("country") or not cn.get("city") or not cn.get("server_no"):
            d_cc, _, d_no = guess_cn_server_defaults(cur)
            cn["country"] = validate_cn_country(ask("国家或地区代码（如 US、JP、SG、HK、TW、GB、DE）", cn.get("country") or d_cc))
            cn["city"] = validate_cn_city(ask("中文城市名称（如 洛杉矶、东京、新加坡、香港、台湾）", cn.get("city") or ""))
            cn["server_no"] = validate_cn_server_no(ask("服务器编号（两位数字，如 01、02）", cn.get("server_no") or d_no))
            dp = ask("默认统一用途（留空按协议自动：主力/日常/高速/备用）", cn.get("default_purpose") or "")
            cn["default_purpose"] = validate_cn_purpose(dp) if dp else ""
            cn.setdefault("prev_node_naming", cur.get("node_naming") if cur.get("node_naming") != "cn_city" else "scene")
            cn.setdefault("overrides", {})
            cn.setdefault("map", {})
        return cn

    while True:
        cur = current()
        cn = cur.get("cn_naming") or {}
        mode_str = "中文城市智能命名（已启用）" if cn.get("enabled") else (cur.get("node_naming") or "legacy")
        print(f"\n自建节点中文显示名称管理 · 当前方式：{mode_str}")
        if cn.get("country"):
            print(f"当前服务器标识：{cn.get('country')}-{cn.get('city')}{cn.get('server_no')}（默认用途：{cn.get('default_purpose') or '按协议自动'}）")
        print("1 查看当前命名方式\n2 预览中文名称\n3 设置或修改国家代码、城市、服务器编号\n4 批量生成并应用中文显示名称\n5 单独修改某个节点的用途或显示名称\n6 恢复原始显示名称\n0 返回")
        print("7 设置可选线路/机房标签与用途名称样式（预览后确认生效）")
        if cn.get("route_label") or cn.get("purpose_style") in ("full","compact"):
            print("线路/机房：",cn.get("route_label") or "未填","；用途名称：",{"full":"完整用途","compact":"功能简称"}.get(cn.get("purpose_style"),"沿用 RC.16"))
        act = menu_choice("请选择", range(8), 0)
        if act == "0":
            return
        if act == "7":
            cfg=_route_dialog(copy.deepcopy(_ensure_cfg(cur)))
            mapping=build_cn_display_map(cur,cfg)
            for before,after in mapping.items(): print(f"  {before} → {after}")
            if mapping and confirm("仅改受管显示名称；客户端固定选择需要重新核对。确认应用"):
                apply_cn_display_names(cur,cfg)
            continue
        if act == "1":
            for tag in sorted((cur.get("access") or {}).keys()):
                disp = (cn.get("map") or {}).get(tag, tag) if cn.get("enabled") else tag
                print(f"  {tag}  →  {disp}")
        elif act == "2":
            cfg = _ensure_cfg(cur)
            preview = build_cn_display_map(cur, cfg)
            print("旧名称 → 新名称 预览（只读；仅作用于订阅输出，不改 S-UI 原始入站）：")
            for old_n, new_n in preview.items():
                print(f"  {old_n}  →  {new_n}")
                for w in check_cn_node_name_rc4_compat(new_n, cfg["country"]):
                    print(f"    [提示] {w}")
            print("提示：Mihomo 等客户端按节点名称保存策略组选择；首次启用中文名后，原有固定节点选择需在客户端重新核对。")
        elif act == "3":
            d_cc, _, d_no = guess_cn_server_defaults(cur)
            cfg = dict(cn)
            cfg["country"] = validate_cn_country(ask("国家或地区代码", cn.get("country") or d_cc))
            cfg["city"] = validate_cn_city(ask("中文城市名称", cn.get("city") or ""))
            cfg["server_no"] = validate_cn_server_no(ask("服务器编号（两位数字）", cn.get("server_no") or d_no))
            dp = ask("默认统一用途（留空按协议自动）", cn.get("default_purpose") or "")
            cfg["default_purpose"] = validate_cn_purpose(dp) if dp else ""
            cfg.setdefault("prev_node_naming", cur.get("node_naming") if cur.get("node_naming") != "cn_city" else "scene")
            candidate = build_cn_display_map(cur,cfg)
            if cn.get("enabled") and (cn.get("purpose_style") in ("full","compact") or cn.get("route_label") or cn.get("source_ids")):
                for before,after in candidate.items(): print(f"  {before} → {after}")
                if confirm("确认更新所示命名并应用"):
                    apply_cn_display_names(cur,cfg)
                continue
            cfg["map"] = candidate
            cur["cn_naming"] = cfg
            save(cur)
            print("已保存服务器中文命名基础信息（如需下发请执行 4 批量应用）。")
        elif act == "4":
            cfg = _ensure_cfg(cur)
            preview = build_cn_display_map(cur, cfg)
            for old_n, new_n in preview.items():
                print(f"  {old_n}  →  {new_n}")
                for w in check_cn_node_name_rc4_compat(new_n, cfg["country"]):
                    print(f"    [提示] {w}")
            print("提示：首次启用后客户端旧固定节点缓存需重新核对；S-UI 入站、UUID、端口、密码与证书保持不变。")
            if confirm("确认应用上述中文显示名称到受管订阅输出"):
                apply_cn_display_names(cur, cfg)
                print("已应用中文显示名称并同步更新受管订阅。")
        elif act == "5":
            cfg = _ensure_cfg(cur)
            tags = sorted((cur.get("access") or {}).keys())
            if not tags:
                raise Stop("当前没有已部署节点。")
            for idx, t in enumerate(tags, 1):
                cur_d = (cfg.get("map") or {}).get(t) or build_cn_display_map(cur, cfg, [t])[t]
                print(f"  {idx} {t}  (当前：{cur_d})")
            sel = menu_choice("选择要修改的节点编号", range(1, len(tags) + 1))
            target_tag = tags[int(sel) - 1]
            ov = dict((cfg.get("overrides") or {}).get(target_tag) or {})
            print("常用安全用途：", " / ".join(CN_SAFE_PURPOSES))
            new_p = ask("新用途名称（回车保持默认，输入 - 填写完整自定义名称）", ov.get("purpose") or "")
            if new_p == "-":
                ov["custom_name"] = ask("完整自定义显示名称", (cfg.get("map") or {}).get(target_tag) or target_tag)
            elif new_p:
                ov.pop("custom_name", None)
                ov["purpose"] = validate_cn_purpose(new_p)
            cfg.setdefault("overrides", {})[target_tag] = ov
            preview = build_cn_display_map(cur, cfg)
            print(f"预览：{target_tag}  →  {preview[target_tag]}")
            for w in check_cn_node_name_rc4_compat(preview[target_tag], cfg["country"]):
                print(f"  [提示] {w}")
            if confirm("确认应用此节点修改"):
                apply_cn_display_names(cur, cfg)
                print("已更新该节点中文显示名称。")
        elif act == "6":
            if not cn.get("enabled"):
                print("当前未启用中文显示名称映射。")
                continue
            if confirm("确认恢复原始显示名称（移除订阅中文映射，保留服务器配置记忆）"):
                restore_original_cn_display_names(cur)
                print("已恢复原始显示名称。")


def node_tags(state,code,number,role="direct"):
    prefix="" if role=="direct" else role+"-"
    technical=f"{state['label'].upper()}-{prefix.upper()}{node_label(code)}-{number:02d}"
    legacy=f"viazen-{state['label']}-{prefix}{code}-{number:02d}"
    scene="【"+protocol_usage(code,role)[0]+"】"+technical
    cn=state.get("cn_naming") or {}
    if state.get("node_naming")=="cn_city" and cn.get("enabled"):
        for src,ident in (cn.get("source_ids") or {}).items():
            if ident==[code,role,number] and src in (state.get("access") or {}):
                disp=(cn.get("map") or {}).get(src,src)
                return disp,{technical,legacy,scene,src,disp}
    if state.get("node_naming")=="cn_city" and cn.get("enabled") and cn.get("country") and cn.get("city") and cn.get("server_no"):
        cn_name=(cn.get("map") or {}).get(technical) or format_cn_node_name(
            cn["country"],cn["city"],cn["server_no"],code,number,role=role,
            purpose=((cn.get("overrides") or {}).get(technical) or {}).get("purpose") or (cn.get("default_purpose") or None),
            route_label=cn.get("route_label",""),purpose_style=cn.get("purpose_style","legacy"),
        )
        return cn_name,{technical,legacy,scene,cn_name}
    custom=state.get("node_titles",{}).get(technical)
    preferred=(custom or scene) if state.get("node_naming") in ("scene","custom") else technical
    return preferred,{technical,legacy,scene,preferred}


def configure_node_names(state,modes,roles):
    choice=menu_choice("新节点名称：1 按用途自动命名；2 技术名称；3 自定义名称；4 中文城市智能命名（旧版不变）；5 中文城市＋可选线路/机房与完整/简称用途",range(1,6),1)
    state["node_naming"]={"1":"scene","2":"technical","3":"custom","4":"cn_city","5":"cn_city"}[choice]
    if choice in ("4","5"):
        d_cc, _, d_no = guess_cn_server_defaults(state)
        country = validate_cn_country(ask("国家或地区代码（如 US、JP、SG、HK、TW、GB、DE）", d_cc))
        city = validate_cn_city(ask("中文城市名称（如 洛杉矶、东京、新加坡、香港、台湾）"))
        server_no = validate_cn_server_no(ask("服务器编号（两位数字，如 01、02）", d_no))
        dp = ask("服务器默认用途（留空按所选样式自动生成；填写则优先）", "")
        def_purpose = validate_cn_purpose(dp) if dp else ""
        planned=[(code,number,"direct") for code,count in modes for number in range(1,count+1)]
        planned.extend(("ws",1,role) for role in roles)
        extra = _route_dialog({"purpose_style":"compact"}) if choice=="5" else {}
        cn_map = {}
        used = set()
        for code, number, role in planned:
            tech = f"{state['label'].upper()}-{'' if role=='direct' else role.upper()+'-'}{node_label(code)}-{number:02d}"
            cand = format_cn_node_name(country, city, server_no, code, number, role=role, purpose=def_purpose or None, **extra)
            if extra and check_cn_node_name_rc4_compat(cand,country):
                raise Stop("新名称与分流规则冲突，未部署："+cand)
            if cand in used:
                raise Stop(f"生成了重复的中文节点名称：{cand}")
            used.add(cand)
            cn_map[tech] = cand
            print(f"预览：{cand}")
            for w in check_cn_node_name_rc4_compat(cand, country):
                print(f"  [提示] {w}")
        state["cn_naming"] = {
            "enabled": True,
            "country": country,
            "city": city,
            "server_no": server_no,
            "default_purpose": def_purpose,
            "prev_node_naming": "scene",
            "overrides": {},
            "map": cn_map,
            **extra,
        }
        return
    if choice!="3":
        return
    titles={}
    planned=[(code,number,"direct") for code,count in modes for number in range(1,count+1)]
    planned.extend(("ws",1,role) for role in roles)
    defaults={node_tags(state,code,number,role)[0] for code,number,role in planned}
    used=set()
    for code,number,role in planned:
        default,_=node_tags(state,code,number,role)
        name=ask("客户端显示名称",default)
        if len(name)>80 or name in used or name!=default and name in defaults:
            raise Stop("节点名称须为唯一的 1 至 80 字符，不能占用另一个节点的默认名称。")
        used.add(name)
        if name!=default:
            technical=node_tags({**state,"node_naming":"technical"},code,number,role)[0]
            titles[technical]=name
    state["node_titles"]=titles


def plan_nodes(state,panel,modes,role="direct",*,automatic=False):
    old={item["tag"]:item for item in panel.rows("inbounds")}
    taken=used_ports() | {item["listen_port"] for item in old.values() if item.get("listen_port")}
    if ts:=state.get("tsubasa"):
        taken.add(ts["port"])
    taken.update((state["panel_port"],state["sub_port"]))
    taken.update(p for rule in state.get("port_rules",{}).values() for p in rule.get("closed",[]))
    automatic_direct=automatic and role=="direct" and state.get("wizard",{}).get("smart")
    layout=state.get("wizard",{}).get("ports",{}).get("direct",{}) if automatic_direct else {}
    if automatic_direct:
        taken.update(smart_reserved_ports(state))
    result=[]
    for key,count in modes:
        for number in range(1,count+1):
            tag,known=node_tags(state,key,number,role)
            if known.intersection(old):
                print(tag,"已存在，保留所有面板设置。")
                continue
            if role!="direct":
                chosen=ingress(state,role)["port"]
            elif key in layout:
                chosen=layout[key][number-1]
            else:
                candidate=next((p for p in range(24401,24591) if p not in taken),None)
                if candidate is None:
                    raise Stop("默认端口范围已无空闲端口，可在自定义方案指定其他端口。")
                chosen=candidate if automatic else port(ask(f"{NAMES[key][0]} 第 {number} 个节点端口",candidate))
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


def verify_tls_profile(profile,identity,target="",paths=None):
    srv=profile.get("server") or {}
    cli=profile.get("client") or {}
    if not srv.get("enabled") or not cli.get("enabled") or cli.get("insecure"):
        raise Stop("TLS 模板未启用或允许跳过证书验证。")
    if not target:
        if (srv.get("reality") or {}).get("enabled") or (cli.get("reality") or {}).get("enabled"):
            raise Stop("普通 TLS 入站引用了 Reality 模板。")
        if paths and tuple(srv.get(field) for field in ("certificate_path","key_path"))!=tuple(map(str,paths)):
            raise Stop("普通 TLS 模板的证书或私钥路径不匹配。")
        if (srv.get("server_name") or cli.get("server_name") or identity)!=identity:
            raise Stop("普通 TLS 模板的客户端身份与公布地址不符。")
        return
    server=srv.get("reality") or {}
    client=cli.get("reality") or {}
    handshake=server.get("handshake") or {}
    public,short=client.get("public_key"),client.get("short_id")
    utls=cli.get("utls") or {}
    private=server.get("private_key","")
    short_ids=server.get("short_id")
    if (not server.get("enabled") or not client.get("enabled") or handshake.get("server")!=target
            or handshake.get("server_port")!=443 or srv.get("server_name")!=target or cli.get("server_name")!=target
            or not utls.get("enabled") or not utls.get("fingerprint") or not reality_parameters(public,short)
            or not isinstance(short_ids,list) or short not in short_ids
            or not isinstance(private,str) or not re.fullmatch(r"[A-Za-z0-9_-]{43}",private)):
        raise Stop("Reality 模板的目标、SNI、指纹、密钥格式或 Short ID 不一致。")
    # RFC 8410 X25519 PKCS#8/SPKI. Keep the raw key out of process arguments and output.
    pkcs8=bytes.fromhex("302e020100300506032b656e04220420")+decode_node_base64(private.encode("ascii"))
    try:
        result=subprocess.run(["openssl","pkey","-inform","DER","-pubout","-outform","DER"],
                              input=pkcs8,capture_output=True,timeout=5,check=False)
    except (OSError,subprocess.TimeoutExpired):
        raise Stop("无法用 OpenSSL 核对 Reality 密钥对。") from None
    expected=bytes.fromhex("302a300506032b656e032100")+decode_node_base64(public.encode("ascii"))
    if result.returncode or not secrets.compare_digest(result.stdout,expected):
        raise Stop("Reality 客户端公钥与服务端私钥不匹配。")


def tls_profile(panel,state,cert,key,target="",role="direct"):
    title=" TLS" if role=="direct" else " "+role.upper()+" TLS"
    name="ViaZen "+state["label"]+(" Reality" if target else title)
    existing=[i for i in panel.rows("tls") if i["name"]==name]
    if len(existing)>1:
        raise Stop("存在同名 TLS 模板，请从面板核对。")
    if existing:
        saved=existing[0]
        verify_tls_profile(saved,ingress(state,role)["host"],target,(cert,key) if not target else None)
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
    matches=[x for x in panel.rows("tls") if x["name"]==name and x.get("server")==srv and x.get("client")==cli]
    if len(matches)!=1:
        raise Stop("TLS 记录未通过回读验证。")
    return matches[0]["id"], True


def client_credentials(config,kind):
    fields={"vless":("uuid",),"tuic":("uuid","password"),"naive":("username","password"),
            "shadowsocks":("password",)}
    row=config.get("shadowsocks16" if kind=="shadowsocks" else kind) or {}
    if not isinstance(row,dict):
        raise Stop("官方客户端的 "+kind+" 认证结构不匹配。")
    auth={key:row.get(key) for key in fields.get(kind,("password",))}
    if any(not isinstance(value,str) or not value for value in auth.values()):
        raise Stop("官方客户端缺少 "+kind+" 必要的认证字段。")
    try:
        if "uuid" in auth:
            auth["uuid"]=str(uuid.UUID(auth["uuid"]))
        if kind=="shadowsocks" and len(base64.b64decode(auth["password"],validate=True))!=16:
            raise ValueError
    except ValueError:
        raise Stop("官方客户端的 "+kind+" 认证格式不匹配。") from None
    return auth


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
        kinds={NAMES[mode][1] for mode in needed}
        if kinds:
            detail=panel.call(f"clients?id={identifier}")["clients"]
            if len(detail)!=1 or detail[0].get("id")!=identifier or not isinstance(detail[0].get("config"),dict):
                raise Stop("无法读取既有订阅客户端的认证配置。")
            row=detail[0]
            config=dict(row["config"])
            if "trojan" in kinds and "trojan" not in config:
                config["trojan"]={"name":client,"password":secrets.token_urlsafe(28)}
            for kind in sorted(kinds):
                client_credentials(config,kind)
            if config!=row["config"]:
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
    remark=f"ViaZen {state['label'].upper()} Native" if state.get("node_naming") else state["label"]
    panel.put("clients","new",{"name":client,"enable":True,"inbounds":[],"links":[],"config":configs,"remark":remark})
    rows=[entry for entry in panel.rows("clients") if entry.get("name")==client and entry.get("enable")]
    if len(rows)!=1:
        raise Stop("未能确认新的订阅客户端。")
    return rows[0]["id"]


def inbound_data(state,mode,tag,port_number,cert_id,reality_id,role="direct",*,bandwidth=None):
    name,published_port=endpoint(state,role,port_number)
    node={"tag":tag,"type":NAMES[mode][1],"enable":True,"listen":ingress(state,role)["listen"],"listen_port":port_number,
          "tls_id":0 if mode=="ss2022" else reality_id if mode in ("reality","reality-grpc") else cert_id,
          "addrs":[{"server":name,"server_port":published_port}]}
    if mode!="ss2022" and (type(node["tls_id"]) is not int or node["tls_id"]<=0):
        raise Stop("已选入站缺少对应的官方 TLS 模板 ID。")
    if mode=="tuic":
        node["congestion_control"]="cubic"
    elif mode=="ss2022":
        node.update(method="2022-blake3-aes-128-gcm",password=base64.b64encode(secrets.token_bytes(16)).decode())
    elif mode in ("ws","trojan-ws"):
        node["transport"]={"type":"ws","path":"/"+secrets.token_hex(12)}
    elif mode in ("reality-grpc","vless-grpc"):
        node["transport"]={"type":"grpc","service_name":"vz-"+secrets.token_hex(12)}
    elif mode=="naive":
        node["network"]="tcp"
    elif mode=="hy2" and bandwidth:
        node.update(bandwidth)
    return node


def hy2_bandwidth():
    value=ask("HY2 服务端上行,下行（Mbps，回车保持自适应）")
    if not value:
        return {}
    fields=value.split(",")
    if len(fields)!=2 or any(not field.isascii() or not field.isdecimal() or not 1<=int(field)<=1000 for field in fields):
        raise Stop("请输入两个 1 至 1000 的实测带宽值，或留空使用自适应。")
    print("S-UI 为客户端反向填入这对上下行速率。")
    return dict(zip(("up_mbps","down_mbps"),map(int,fields)))


def read_node_exports(state):
    links,unchecked=check_uri_body(subscription(state,state["client_name"]))
    sing=json.loads(subscription(state,state["client_name"],"json"))
    nodes=sing.get("outbounds") if isinstance(sing,dict) else []
    if not isinstance(nodes,list):
        raise Stop("官方 sing-box 输出没有 outbounds。")
    return nodes,links,unchecked


def check_node_exports(inbound,config,profiles,exports):
    kind=inbound["type"]
    auth=client_credentials(config,kind)
    if kind=="shadowsocks":
        method=inbound.get("method")
        if method!="2022-blake3-aes-128-gcm":
            raise Stop("该 Shadowsocks 方法不属于本脚本受管的 SS2022 组合。")
        try:
            if len(base64.b64decode(inbound.get("password",""),validate=True))!=16:
                raise ValueError
        except (ValueError,TypeError):
            raise Stop("SS2022 服务端密钥格式不匹配。") from None
        auth={"method":method,"password":inbound["password"]+":"+auth["password"]}
    tls_id=inbound.get("tls_id")
    profile=profiles.get(tls_id)
    if (kind=="shadowsocks" and tls_id) or (kind!="shadowsocks" and not profile):
        raise Stop("入站 TLS 引用与协议不符。")
    transport=inbound.get("transport") or {}
    protocol=transport.get("type","")
    flow=((config.get("vless") or {}).get("flow") or "") if kind=="vless" and tls_id and not protocol else ""
    addrs=inbound.get("addrs") or []
    if not addrs or not isinstance(inbound.get("out_json"),dict) or inbound["out_json"].get("type")!=kind:
        raise Stop("入站缺少公布地址或官方出站定义。")
    for address in addrs:
        server,p=node_endpoint(address["server"],address["server_port"])
        tls={}
        server_reality={}
        if profile:
            srv,cli=profile.get("server") or {},profile.get("client") or {}
            server_reality=srv.get("reality") or {}
            target=(server_reality.get("handshake") or {}).get("server","") if server_reality.get("enabled") else ""
            if server_reality.get("enabled") and not target:
                raise Stop("Reality 模板缺少握手目标。")
            verify_tls_profile(profile,server,target)
            tls={**cli,**(address.get("tls") or {})}
            if not tls.get("enabled") or tls.get("insecure") or tls.get("disable_sni"):
                raise Stop("公布地址的 TLS 覆盖禁用身份检查或 SNI。")
        sni=tls.get("server_name") or server
        reality=(tls.get("reality") or {}) if server_reality.get("enabled") else {}
        if reality and not reality.get("enabled"):
            raise Stop("公布地址的 Reality 覆盖未启用。")
        nodes,links,_=exports
        matching=[node for node in nodes if isinstance(node,dict) and
                  (node.get("type"),node.get("server"),node.get("server_port"))==(kind,server,p)]
        if len(matching)!=1:
            raise Stop("官方 sing-box 输出缺少唯一的入站端点。")
        node=matching[0]
        actual=node.get("tls") or {}
        actual_reality=actual.get("reality") or {}
        actual_transport=node.get("transport") or {}
        fingerprint=(tls.get("utls") or {}).get("fingerprint")
        exported_auth={key:node.get(key) for key in auth}
        if "uuid" in auth:
            exported_auth["uuid"]=str(uuid.UUID(exported_auth["uuid"]))
        if (exported_auth!=auth or actual_transport.get("type","")!=protocol or
                (kind=="vless" and (node.get("flow") or "")!=flow) or
                any(actual_transport.get(field)!=transport[field] for field in
                    ("type","path","service_name","max_early_data","early_data_header_name") if field in transport)):
            raise Stop("官方 sing-box 输出的认证、Flow 或传输参数与入站不符。")
        if (bool(actual.get("enabled"))!=bool(profile) or actual.get("insecure") or
                (profile and (actual.get("server_name") or server)!=sni) or
                (bool(actual_reality.get("enabled"))!=bool(reality)) or (reality and (
                    actual_reality.get("public_key")!=reality.get("public_key") or
                    actual_reality.get("short_id") not in (server_reality.get("short_id") or []) or
                    (actual.get("utls") or {}).get("fingerprint")!=fingerprint))):
            raise Stop("官方 sing-box 输出的 TLS 身份或 Reality 参数与入站不符。")
        ws_host=""
        if protocol=="ws":
            ws_host=(transport.get("headers") or {}).get("Host") or (sni if profile else "")
            if ws_host and (actual_transport.get("headers") or {}).get("Host")!=ws_host:
                raise Stop("官方 sing-box 输出的 WebSocket Host 与入站不符。")
        def matches_uri(link):
            scheme,remote,port,credential,params=link
            if (scheme,remote,port,credential)!=(kind,server,p,auth):
                return False
            if profile and (params.get("peer" if kind=="naive" else "sni") or server)!=sni:
                return False
            if any(params.get(field) in ("1","true") for field in ("insecure","allowInsecure","allow_insecure","skip-cert-verify")):
                return False
            if reality and (params.get("security")!="reality" or params.get("pbk")!=reality.get("public_key")
                            or params.get("sid") not in (server_reality.get("short_id") or []) or params.get("fp")!=fingerprint):
                return False
            if kind=="vless" and (params.get("flow") or "")!=flow:
                return False
            if protocol=="ws":
                path=transport.get("path") or "/"
                early=transport.get("max_early_data")
                if early and transport.get("early_data_header_name")=="Sec-WebSocket-Protocol":
                    path+=("&" if "?" in path else "?")+f"ed={early}"
                return (params.get("type")=="ws" and (params.get("path") or "/")==path
                        and (not ws_host or params.get("host")==ws_host))
            if protocol=="grpc":
                return params.get("type")=="grpc" and params.get("serviceName","")==transport.get("service_name","")
            return kind not in ("vless","trojan") or params.get("type","tcp")=="tcp"
        if not any(matches_uri(link) for link in links):
            raise Stop("官方分享 URI 缺少匹配的端点、认证、TLS 或传输参数。")


def verify_subscriptions(state,panel,client_id,inbounds):
    exports=read_node_exports(state)
    if inbounds:
        client=panel.call(f"clients?id={client_id}")["clients"][0]
        profiles={item["id"]:item for item in panel.rows("tls")}
        for inbound in inbounds:
            try:
                check_node_exports(inbound,client["config"],profiles,exports)
            except (Stop,ValueError,KeyError,TypeError,AttributeError) as error:
                raise Stop(inbound["tag"]+"： "+(str(error) if isinstance(error,Stop) else "官方参数结构不符。")) from None
    yaml=subscription(state,state["client_name"],"clash")
    if not re.search(br"(?m)^proxies:\s*$",yaml):
        raise Stop("官方 Clash / Mihomo 输出缺少节点列表。")
    subscription(state,secrets.token_urlsafe(30),reject=True)
    if ipv6_enabled(state):
        subscription(state,state["client_name"],connect_address=state.get("address6") or state["address"])
    return len(exports[1])+exports[2]


def check_listeners(state,planned,role="direct"):
    if set((state["panel_port"],state["sub_port"])) - used_ports():
        raise Stop("面板或订阅服务没有监听。")
    for key,tag,port_number in planned:
        expected=("tcp","udp") if NAMES[key][2]=="both" else (NAMES[key][2],)
        for transport in expected:
            family=["-6"] if ipv6_enabled(state) and role in ("direct","domain") else []
            listing=output(["ss",*family,"-H","-lnt" if transport=="tcp" else "-Hlnu",f"sport = :{port_number}"])
            if not listing:
                raise Stop(f"{tag} 未发现预期的 {transport.upper()} 监听。")


def edge_certificate(state,role,*,automatic=False,dns_token=""):
    entry=ingress(state,role)
    location=CERTS/role
    cert,key=location/"fullchain.pem",location/"privkey.pem"
    if cert.exists() and key.exists():
        check_tls(cert,key,entry["host"])
        verify_sui_tls_access(cert,key)
        return cert,key,entry.get("certificate_source","import")
    print("回源证书须覆盖",entry["host"],"并由系统信任。")
    data,source=certificate_material([entry["host"]],role,edge=role in ("cdn","tunnel"),
        email_hint=state.get("wizard",{}).get("email","") if automatic else "",dns_token=dns_token,automatic=automatic)
    sui_tls_directory(CERTS)
    gid=sui_tls_directory(location)
    for path,blob in zip((cert,key),data):
        atomic(path,blob,0o640)
        os.chown(path,0,gid)
    verify_sui_tls_access(cert,key)
    entry["certificate_source"]=source
    save(state)
    return cert,key,source


def readiness(entry,origin_port,*,leaf=None):
    ctx=ssl.create_default_context()
    loopback=entry.get("probe_loopback","127.0.0.1")
    if loopback not in ("127.0.0.1","::1"):raise Stop("无效的本地证书探测地址。")
    with socket.create_connection((loopback,origin_port),timeout=5) as raw:
        with ctx.wrap_socket(raw,server_hostname=entry["host"]) as connection:
            if leaf:
                end="-----END CERTIFICATE-----"
                expected=ssl.PEM_cert_to_DER_cert(leaf.read_text().split(end,1)[0]+end)
                if connection.getpeercert(binary_form=True)!=expected:
                    raise Stop("HTTPS 后台尚未提供更新后的证书。")


def batch(modes=None,role="direct",panel=None,*,show=True,upgrade_ip=False,automatic=False,dns_token="",backup=None):
    require_root()
    state=current()
    verify_ipv6_plan(state)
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
    sub_edges=None
    if state.get("subscription_front")=="cdn":
        if state.get("public"):
            sub_nets=state["subscription_nets"]
        else:
            sub_nets,sub_edges=check_subscription_edge(sub_host(state),state["address"],state["zone"],state["sub_port"],dns_token)
    elif not ip_identity(sub_host(state)):
        verify_direct_dns(sub_host(state),selected_addresses(state),wait=automatic)
    nets={}
    if role=="direct":
        if entry["host"]!=sub_host(state) and not ip_identity(entry["host"]):
            verify_direct_dns(entry["host"],selected_addresses(state),wait=automatic)
    elif role=="domain":
        if not state.get("public"):
            raise Stop("请先使原订阅就绪；当前迁移保留其独立证书和端口。")
        verify_direct_dns(entry["host"],selected_addresses(state))
    else:
        if not state.get("public"):
            raise Stop("请先完成直连订阅，再启用可选入口。")
        if role=="cdn" and (entry["port"] not in CDN_PORTS or not automatic and not confirm("已为该域名确认 Full (strict)、WebSocket 与服务条款")):
            raise Stop("CDN 回源要求未确认。")
        nets=cloud_nets()
        if role=="cdn":
            if not state.get("zone"):
                raise Stop("CDN 验证需要授权的 Cloudflare 区域。")
            dns_token=dns_token or cloudflare_token(state["zone"])
            dns_api_plan(state["zone"],dns_plan(state,[role]),dns_token,write=False)
            require_cloudflare_edge_settings(state["zone"],dns_token,hostname=entry["host"],websockets=True)
        verify_edge_dns(entry["host"],nets)
        if role=="tunnel":
            token=dns_token or cloudflare_token(state.get("zone",""))
            if not state.get("zone") or not re.fullmatch(r"[A-Za-z0-9_-]{25,120}",token):
                raise Stop("命名 Tunnel 须核对官方 DNS 记录。")
            dns_api_plan(state["zone"],dns_plan(state,[role]),token,write=False)
            check_connector(entry)
    panel=panel or Panel(state)
    ip_mode=role=="direct" and bool(ip_identity(entry["host"]))
    modes=(modes if modes is not None else mode_selection(ip_mode)) if role=="direct" else [("ws",1)]
    if ip_mode and any(code not in IP_CANDIDATES for code,_ in modes):
        raise Stop("请求的节点超出 IP 模式兼容范围。")
    planned=plan_nodes(state,panel,modes,role,automatic=automatic)
    if not planned and not (ip_mode and not state.get("public") and state["plan"]):
        print("所选节点均已存在。原面板配置保持不变。")
        return
    reality_target=""
    if wants_reality((mode,1) for mode,_,_ in planned):
        templates=[i for i in panel.rows("tls") if i["name"]=="ViaZen "+state["label"]+" Reality"]
        previous=templates[0].get("server",{}).get("reality",{}).get("handshake",{}).get("server") if len(templates)==1 else None
        chosen=previous or (state.get("wizard",{}).get("reality_target") if automatic else None)
        if chosen:
            try:
                validate_reality_target(chosen,state)
                reality_target=chosen
            except Stop as exc:
                print(exc)
        elif not automatic or not state.get("wizard",{}).get("smart"):
            reality_target=choose_reality_target(state,allow_pending=True)
        if not reality_target:
            print("[待处理] REALITY 需要获授权且通过检查的目标。")
            planned=[node for node in planned if node[0] not in ("reality","reality-grpc")]
            if not planned:
                return
    print("计划",entry["host"],ENTRY_NAMES[role],"· 使用原 S-UI 管理 · 备份后逐条新增")
    for mode,tag,selected_port in planned:
        print_protocol(mode,role=role,prefix=tag+" ",detail=f" {NAMES[mode][2].upper()} {selected_port}")
    print("本轮只开放通过本机检查的新端口。若有云安全组或 NAT，仍需按清单在其后台设置。")
    bandwidth=hy2_bandwidth() if not automatic and role=="direct" and any(mode=="hy2" for mode,_,_ in planned) else None
    if not automatic and not confirm("授权上述节点创建和独立防火墙开放"):
        raise Stop("已取消批量新增。")
    (backup or official_backup)()
    certificate_ready=True
    if state.get("ip_light") and not upgrade_ip and not state.get("certificate_source"):
        if not ip_mode or any(key not in IP_LIGHT for key,_,_ in planned):
            raise Stop("轻量模式仅启用 Reality 和 SS2022。请从向导 01 升级。")
        certificate_ready=False
        cert=key=None
    elif not state.get("certificate_source"):
        try:
            cert,key=certificate(state,dns_token) if dns_token else certificate(state)
            save(state)
        except (Stop,OSError) as error:
            print("可信证书未完成：",str(error) if isinstance(error,Stop) else "本机文件或网络不可用。")
            if ip_mode and state.get("wizard",{}).get("smart") and not upgrade_ip and planned and all(
                mode in IP_LIGHT for mode,_,_ in planned
            ):
                certificate_ready=False
                cert=key=None
                print("先部署所选免证书节点，HTTPS 与其他节点保留待续接。")
            else:
                raise PrerequisitePending("共享证书尚未可用，剩余已选协议保留。处理证书后可从菜单 01 继续。") from None
    else:
        cert,key=CERTS/"fullchain.pem",CERTS/"privkey.pem"
        base_tls(state,cert,key)
    if certificate_ready:
        verify_sui_tls_access(cert,key)
        settings(panel,state,cert,key)
        bind_certificate(state["certificate_source"],cert,key,"s-ui.service",sub_host(state),state["sub_port"],"subscription")
    client_id=native_client(panel,state,(key for key,_,_ in planned))
    if any(mode=="tls-vision" for mode,_,_ in planned):
        selected=panel.call(f"clients?id={client_id}")["clients"]
        if len(selected)!=1 or (selected[0].get("config",{}).get("vless") or {}).get("flow")!="xtls-rprx-vision":
            raise Stop("VLESS TLS + Vision 需要用户已设置 Vision 流控。现有用户未改动，请在官方面板确认后续接。")
    node_cert,node_key,edge_source=(cert,key,"import") if role=="direct" else edge_certificate(state,role,automatic=automatic,dns_token=dns_token)
    cert_id=tls_profile(panel,state,node_cert,node_key,role=role)[0] if certificate_ready else 0
    reality_id=tls_profile(panel,state,cert,key,reality_target)[0] if reality_target else 0
    state["staged"]=[p for _,_,p in planned]
    state["pending"]={tag:p for _,tag,p in planned}
    save(state)
    refresh_guard(state)
    created={}
    checked=[]
    before={i["tag"] for i in panel.rows("inbounds")}
    try:
        if before.intersection(state["pending"]):
            raise Stop("检测到面板并发更改，已停止。")
        for mode,tag,p in planned:
            print("正在通过官方 API 创建",tag,flush=True)
            doc=inbound_data(state,mode,tag,p,cert_id,reality_id,role,bandwidth=bandwidth)
            try:
                panel.put("inbounds","new",doc,client_id)
            except Stop as error:
                raise Stop(f"{tag}：{error} 本次批次停止，原有入站继续保留。") from None
            candidates=[i for i in panel.rows("inbounds") if i["tag"]==tag]
            if len(candidates)!=1:
                raise Stop("未能唯一回读新入站。")
            created[tag]=candidates[0]["id"]
            reread=panel.inbound(created[tag])
            if any(reread.get(k)!=v for k,v in doc.items()):
                raise Stop("新入站与部署计划不符。")
            checked.append(reread)
            print(tag,"入站已创建并回读；监听及客户端连接待验证。",flush=True)
        clients=[i for i in panel.rows("clients") if i["id"]==client_id]
        if len(clients)!=1 or not set(created.values()).issubset(clients[0]["inbounds"]):
            raise Stop("未确认所有新入站均关联到现有订阅。")
        check_listeners(state,planned,role)
        if planned:
            print("本批入站均已监听；正在核对 TLS／官方订阅参数。",flush=True)
        if role!="direct":
            readiness(entry,planned[0][2])
        links=verify_subscriptions(state,panel,client_id,checked) if certificate_ready else 0
        ready={**state,"public":certificate_ready,"staged":[],"pending":{},"phase":"就绪" if certificate_ready else "IP 节点就绪，HTTPS 待证书"}
        if certificate_ready:
            ready.pop("ip_light",None)
        elif ip_mode:
            ready["ip_light"]=True
        if sub_nets:
            ready["subscription_nets"]=sub_nets
        ready["plan"]={**state["plan"],**state["pending"]}
        ready["access"]={**state.get("access",{}),**{tag:{"port":p,"role":role,"transport":NAMES[mode][2],**(nets if role=="cdn" else {})} for mode,tag,p in planned}}
        sync_xray=bool(state.get("xray_client") and (state.get("xray_sync_pending") or
                      any(NAMES[mode][1] in ("vless","trojan") for mode,_,_ in planned)))
        if sync_xray:
            ready.pop("xray_verified",None)
            ready["xray_sync_pending"]=True
        if role!="direct":
            bind_certificate(edge_source,node_cert,node_key,"s-ui.service",entry["host"],planned[0][2])
        refresh_guard(ready)
        if sub_edges:
            try:
                check_public_subscription(subscription(ready,ready["client_name"],external=True),sub_edges)
            except Stop:
                refresh_guard(state)
                raise
        save(ready)
    except (Stop,OSError,ValueError,KeyboardInterrupt):
        refresh_guard(state)
        print("批量新增未完成。新增端口继续隔离，尝试撤销已回读确认的本次入站。")
        for tag,identifier in reversed(list(created.items())):
            try:
                found=panel.inbound(identifier)
                if found["tag"]==tag and found["listen_port"]==state["pending"][tag] and tag not in before:
                    panel.put("inbounds","del",tag)
            except Stop:
                print("需在官方面板核对",tag)
        still=[item for item in panel.rows("inbounds") if item["tag"] in state["pending"] or item.get("listen_port") in state["staged"]]
        if not still:
            state.update(pending={},staged=[])
            refresh_guard(state)
            save(state)
        else:
            print("现有入站仍由原面板管理。请用「中断恢复」核对本次新增对象。")
        raise
    print("本批新增",len(created),"个入站，已通过本机监听检查。")
    if sync_xray:
        try:
            count,_=xray_subscription(ready,panel,existing_only=True)
            print(f"已同步原 v2rayNG/v2rayN 订阅，核对 {count} 个入站。原地址及认证保留。")
        except (Stop,OSError,ValueError,KeyError):
            print("节点已完成；原兼容订阅同步待处理。请到 03 → 7 → 2 同步，同一节点无需重建。")
    for mode,tag,_ in planned:
        print_protocol(mode,role=role,prefix=tag+" ")
    if certificate_ready:
        print("本批入站已核对官方客户端参数；全量 HTTPS 订阅返回",links,"条分享 URI。")
        if any(code=="naive" for code,_,_ in planned):
            print("同一 Naive 入站可返回两种分享格式，URI 条数与入站数分别统计。")
    print("请核对云安全组。客户端导入、真实连接与测速均待实测。")
    if not certificate_ready:
        print("仅完成不依赖 IP 证书的节点部署。HTTPS 订阅没有开放。完成证书后可从向导继续。")
    elif show:
        show_links(ready)


def display_share(label,value,*,qr=False,qr_unavailable=""):
    print(label)
    print(value)
    if qr:
        encoder=shutil.which("qrencode")
        if qr_unavailable:
            print(qr_unavailable)
        elif not encoder:
            print("本机未安装 qrencode。可从 S-UI 对应用户的分享页复制，或复制上方完整文本。")
        elif len(value.encode())>1100:
            print("本机终端二维码内容过长，请复制上方完整文本。")
        else:
            try:
                result=subprocess.run([encoder,"-t","ANSIUTF8","-m","4"],input=value.encode(),stderr=subprocess.DEVNULL,timeout=10)
            except subprocess.TimeoutExpired:
                print("本机二维码编码超时，请复制上方完整文本。")
                return
            except OSError:
                print("无法启动本机二维码编码器，请复制上方完整文本。")
                return
            if result.returncode!=0:
                print("二维码生成失败，请复制上方完整文本。")


def decode_node_base64(value):
    return base64.b64decode(value+b"="*(-len(value)%4),altchars=b"-_",validate=True)


def subscription_lines(data,*,allow_empty_lines=False):
    try:
        decoded=decode_node_base64(b"".join(data.split())) if b"://" not in data else data
        lines=decoded.decode("utf-8").strip().splitlines()
    except (ValueError,UnicodeError):
        raise Stop("订阅响应不能解码为 Base64 或明文 URI。请在 S-UI 核对订阅设置。") from None
    if allow_empty_lines:
        lines=[line for line in lines if line]
    if not lines or any(not re.fullmatch(r"[a-z][a-z0-9+.-]*://[^\s\x00-\x1f\x7f]+",line) for line in lines):
        raise Stop("订阅正文含空内容或非 URI 行。请核对返回正文、授权和订阅用户。")
    return lines


URI_TYPES={"vless":"vless","vmess":"vmess","ss":"shadowsocks","trojan":"trojan","hy2":"hysteria2",
           "hysteria2":"hysteria2","tuic":"tuic","anytls":"anytls","http2":"naive",
           "naive+https":"naive","socks":"socks"}


def node_endpoint(address,p):
    if not isinstance(address,str) or not address or type(p) not in (str,int) or not 1<=int(p)<=65535:
        raise ValueError
    try:
        canonical=str(ipaddress.ip_address(address))
    except ValueError:
        if not HOST_RE.fullmatch(address.lower().rstrip(".")):
            raise ValueError from None
        canonical=address.lower().rstrip(".")
    return canonical,int(p)


def reality_parameters(public,short):
    return (isinstance(public,str) and bool(re.fullmatch(r"[A-Za-z0-9_-]{43}",public))
            and isinstance(short,str) and bool(re.fullmatch(r"(?:[0-9a-fA-F]{2}){0,8}",short)))


def parse_node_uri(line):
    entry=urllib.parse.urlsplit(line)
    if entry.scheme not in URI_TYPES:
        return None
    encoded=line.split("://",1)[1].split("#",1)[0].split("?",1)[0]
    if entry.scheme=="vmess":
        doc=json.loads(decode_node_base64(encoded.encode("ascii")))
        address,p=node_endpoint(doc["add"],doc["port"])
        return "vmess",address,p,{"uuid":str(uuid.UUID(doc["id"]))},{}
    if entry.scheme=="ss" and "@" not in entry.netloc:
        legacy=decode_node_base64(encoded.encode("ascii")).decode()
        user,sep,endpoint_text=legacy.rpartition("@")
        if not sep:
            raise ValueError
        entry=urllib.parse.urlsplit("ss://"+urllib.parse.quote(user,safe="")+"@"+endpoint_text)
    if entry.scheme=="http2" and "@" not in entry.netloc:
        authority=decode_node_base64(encoded.encode("ascii")).decode()
        entry=urllib.parse.urlsplit("http2://"+authority+"?"+entry.query)
    address,p=node_endpoint(entry.hostname,entry.port)
    info=urllib.parse.unquote(entry.username or "",errors="strict")
    password=urllib.parse.unquote(entry.password or "",errors="strict")
    query=urllib.parse.parse_qs(entry.query,keep_blank_values=True,max_num_fields=64)
    if any(len(values)!=1 for values in query.values()):
        raise ValueError
    params={key:values[0] for key,values in query.items()}
    kind=URI_TYPES[entry.scheme]
    if kind in ("vless","tuic"):
        auth={"uuid":str(uuid.UUID(info))}
        if kind=="tuic":
            auth["password"]=password
        elif params.get("type","tcp") not in ("tcp","raw","ws","grpc","http","h2","httpupgrade","xhttp","splithttp","kcp","quic"):
            raise ValueError
        if params.get("security")=="reality" and (
                not params.get("sni") or not params.get("fp") or
                not reality_parameters(params.get("pbk"),params.get("sid"))):
            raise ValueError
    elif kind=="shadowsocks":
        if entry.password is not None:
            method,secret=info,password
        else:
            value=info if ":" in info else decode_node_base64(info.encode("ascii")).decode()
            method,_,secret=value.partition(":")
        auth={"method":method,"password":secret}
        if method.startswith("2022-"):
            size={"2022-blake3-aes-128-gcm":16,"2022-blake3-aes-256-gcm":32,
                  "2022-blake3-chacha20-poly1305":32}[method]
            if any(len(decode_node_base64(key.encode("ascii")))!=size for key in secret.split(":")):
                raise ValueError
    elif kind=="naive" or (kind=="socks" and entry.username is not None):
        auth={"username":info,"password":password}
    elif kind=="socks":
        auth={}
    else:
        auth={"password":info if entry.password is None else info+":"+password}
    if not all(auth.values()):
        raise ValueError
    return kind,address,p,auth,params


def check_uri_body(data,*,allow_empty_lines=False):
    lines=subscription_lines(data,allow_empty_lines=allow_empty_lines)
    nodes=[]
    unchecked=0
    errors=[]
    for index,line in enumerate(lines,1):
        try:
            node=parse_node_uri(line)
        except (ValueError,TypeError,KeyError,AttributeError):
            errors.append(str(index))
        else:
            if node is None:
                unchecked+=1
            else:
                nodes.append(node)
    if errors:
        raise Stop("订阅正文格式通过，但以下行的节点参数缺失或无效："+ "、".join(errors[:12]))
    if not nodes:
        raise Stop("订阅没有可检查参数的节点，请在 S-UI 或 Sub-Store 核对兼容输出。")
    return nodes,unchecked


def subscription_targets(state):
    targets=[("普通订阅",state["client_name"])]
    if state.get("xray_verified") and state.get("xray_client"):
        targets.append(("VLESS/Trojan 兼容订阅",state["xray_client"]))
    return targets


def check_subscription_delivery(state,targets):
    passed=[]
    print("使用 v2rayNG 2.3.11 的默认请求标识，在本机回环执行只读检查。")
    for label,name in targets:
        headers={}
        try:
            data=subscription(state,name,user_agent="v2rayNG/2.3.11",headers=headers)
        except ssl.SSLError:
            print(label,"下载未通过，TLS 握手或证书验证失败。")
            continue
        except (OSError,http.client.HTTPException):
            print(label,"下载未通过，本机订阅端口或 HTTP 响应异常。")
            continue
        except Stop as error:
            print(label,"下载或响应校验未通过。",str(error))
            continue
        print(label,"下载通过，本机证书验证及 HTTP 200。")
        if headers:
            print("响应元数据：", "、".join(field+(" 有" if present else " 无") for field,present in headers.items()))
        try:
            nodes,unchecked=check_uri_body(data)
            if name!=state["client_name"] and (unchecked or any(node[0] not in ("vless","trojan") for node in nodes)):
                raise Stop("正文超出兼容订阅的 VLESS/Trojan 范围，请核对受管用户的入站关联。")
        except Stop as error:
            print(label,"正文检查未通过。",str(error))
            continue
        print(label,f"正文检查通过，{len(nodes)} 条 URI 基本参数通过，{unchecked} 条类型未检查。")
        passed.append((label,name))
    print("手机端下载、导入与刷新、业务连接、延迟测试均需在客户端分别验证。")
    return passed


def check_copied_subscription(state,targets):
    supplied=getpass.getpass("粘贴客户端填写的单行订阅地址（隐藏输入，空白返回）：")
    if not supplied:
        return
    if len(supplied)>4096 or not re.fullmatch(r"[!-~]+",supplied):
        print("输入含空白、非 ASCII 字符或过长，请从官方用户分享页复制完整单行地址。")
        return
    try:
        candidate=urllib.parse.urlsplit(supplied)
    except ValueError:
        print("输入无法识别为 HTTPS 地址。")
        return
    if candidate.scheme!="https" or not candidate.netloc or candidate.username is not None:
        print("请填写完整的 HTTPS 订阅地址。")
        return
    expected=[(label,subscription(state,name,external=True)) for label,name in targets]
    for label,address in expected:
        if supplied==address:
            print(label,"与当前发放地址逐字符一致。仅核对地址，未发起网络请求。")
            return
    target=urllib.parse.urlsplit(expected[0][1])
    prefix,_,identifier=candidate.path.rpartition("/")
    expected_prefix,_,_=target.path.rpartition("/")
    differences=[]
    if candidate.netloc!=target.netloc:
        differences.append("主机或端口")
    if prefix!=expected_prefix:
        differences.append("订阅路径")
    if identifier not in {urllib.parse.urlsplit(address).path.rsplit("/",1)[-1] for _,address in expected}:
        differences.append("用户标识")
    if candidate.query or candidate.fragment:
        differences.append("格式参数或片段")
    print("与当前发放地址不一致。核对","、".join(differences) or "地址原文", "。未显示输入，也未发起网络请求。",sep="")


def xray_subscription(state,panel,*,existing_only=False):
    if not state.get("public") or state.get("pending") or state.get("staged"):
        raise Stop("请先完成原生 HTTPS 订阅及待恢复的部署。")
    users=panel.rows("clients")
    source=[row for row in users if row.get("name")==state["client_name"] and row.get("enable")]
    if len(source)!=1:
        raise Stop("未找到唯一启用的全量订阅用户。")
    associated=set(source[0]["inbounds"])
    chosen=[row for row in panel.rows("inbounds") if row.get("enable") and row["id"] in associated
            and row.get("tag") in state["plan"] and row.get("type") in ("vless","trojan")]
    if not chosen and not state.get("xray_client"):
        raise Stop("没有可提供给 Xray 客户端的受管 VLESS 或 Trojan 节点。")
    ids=sorted(row["id"] for row in chosen)
    name=state.get("xray_client","")
    if not name:
        name=secrets.token_urlsafe(30)
        state["xray_client"]=name
        state["xray_create_pending"]=True
        save(state)
    elif not re.fullmatch(r"[A-Za-z0-9_-]{40}",name) or name==state["client_name"]:
        raise Stop("兼容订阅的受管标识无效。")
    managed=[row for row in users if row.get("name")==name]
    legacy_remark=f"ViaZen {state['label']} Xray"
    remark=f"ViaZen {state['label'].upper()} Xray" if state.get("node_naming") else legacy_remark
    if managed:
        if len(managed)!=1 or not managed[0].get("enable") or managed[0].get("remark") not in (remark,legacy_remark):
            raise Stop("兼容订阅用户已停用或已不符合受管标识。请先核对官方面板。")
        if sorted(managed[0].get("inbounds") or [])!=ids:
            info=panel.call(f"clients?id={managed[0]['id']}")["clients"]
            if len(info)!=1 or info[0].get("name")!=name or info[0].get("remark")!=managed[0].get("remark"):
                raise Stop("无法唯一回读兼容订阅用户，已保留原有关联。")
            panel.put("clients","edit",dict(info[0],inbounds=ids))
    else:
        if existing_only or not ids:
            raise Stop("未找到既有兼容用户。未新建身份，请先在面板核对原用户。")
        config={"vless":{"name":name,"uuid":str(uuid.uuid4()),"flow":"xtls-rprx-vision"},
                "trojan":{"name":name,"password":secrets.token_urlsafe(28)}}
        panel.put("clients","new",{"name":name,"enable":True,"inbounds":ids,"links":[],
                                   "config":config,"remark":remark})
    matched=[row for row in panel.rows("clients") if row.get("name")==name and row.get("enable")]
    if len(matched)!=1 or sorted(matched[0].get("inbounds") or [])!=ids:
        raise Stop("兼容订阅的官方入站关联回读未通过。")
    if not ids:
        state.pop("xray_verified",None)
        state.pop("xray_sync_pending",None)
        state.pop("xray_create_pending",None)
        save(state)
        return 0,None
    view={**state,"client_name":name}
    verify_subscriptions(view,panel,matched[0]["id"],[panel.inbound(i) for i in ids])
    body=subscription(view,name)
    nodes,unchecked=check_uri_body(body)
    if unchecked or any(node[0] not in ("vless","trojan") for node in nodes):
        raise Stop("Xray 兼容订阅包含不在计划中的协议。")
    if not state.get("xray_verified") or state.get("xray_sync_pending") or state.get("xray_create_pending"):
        state["xray_verified"]=True
        state.pop("xray_sync_pending",None)
        state.pop("xray_create_pending",None)
        save(state)
    return len(chosen),subscription(view,name,external=True)


def xray_menu(state):
    action=menu_choice("1 查看原兼容订阅／二维码；2 创建或同步兼容订阅；0 返回",range(3),1)
    if action=="0":
        return
    if action=="1":
        if not state.get("xray_client"):
            raise Stop("没有已建立的兼容订阅，可选择 2 创建。")
        if not state.get("xray_verified"):
            print("原地址保持，当前关联有待核对；可选择 2 同步。")
        if confirm("在当前可信终端显示原兼容订阅地址"):
            display_share("v2rayNG/v2rayN HTTPS 订阅",subscription(state,state["xray_client"],external=True),
                          qr=confirm("生成此地址的二维码"))
        return
    if not confirm("创建或同步独立兼容用户，仅关联受管 VLESS 和 Trojan，保留原订阅及认证"):
        return
    with shell_lock("兼容订阅同步"):
        state=current()
        existing_only=bool(state.get("xray_client") and not state.get("xray_create_pending"))
        count,url=xray_subscription(state,Panel(state,use_initial=True),existing_only=existing_only)
    print(f"官方兼容订阅已核对 {count} 个入站；实际导入与业务连接请在客户端验证。")
    if url and confirm("在当前可信终端显示兼容订阅地址"):
        display_share("v2rayNG/v2rayN HTTPS 订阅",url,qr=confirm("生成此地址的二维码"))


def show_links(state,*,select=False):
    qr=False
    selected=""
    if select:
        selected=menu_choice("1 通用/Shadowrocket；2 Mihomo；3 sing-box；4 Happ；5 单节点；6 订阅下载与正文检查；7 v2rayNG/v2rayN 专用订阅；8 核对客户端填写的订阅地址；9 第二域名订阅；0 返回",range(10),1)
        if selected=="0":
            return
        if selected=="7":
            xray_menu(state)
            return
        if selected not in ("6","8"):
            qr=confirm("同时在本机终端生成二维码")
    if selected=="5" or selected not in ("6","8") and state.get("ip_light") and not state.get("public"):
        if not confirm("从官方面板读取单节点 URI 并在当前可信终端显示"):
            return
        panel=Panel(state,use_initial=True)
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
            if not re.fullmatch(r"(?:ss|vless|trojan|tuic|hy2|hysteria2|anytls|http2|naive\+https)://[^\s\x00-\x1f\x7f]+",uri):
                continue
            if not state.get("public"):
                addr=urllib.parse.urlsplit(uri)
                if addr.hostname!=state["address"] or addr.port!=state["plan"].get(link["remark"]):
                    continue
            display_share(link["remark"],uri,qr=qr)
            shown+=1
        if not shown:
            raise Stop("未读到与轻量入口匹配的官方 URI，请在 S-UI 客户端详情查看。")
        return
    if not state.get("public") or not state.get("client_name"):
        raise Stop("尚无已完成本机验证的远程订阅。")
    if selected=="9":
        alias=state.get("subscription_alias")
        if not alias or not active("viazen-subscription-alias.service"):
            raise Stop("第二域名订阅尚未就绪。请从菜单 07 → 4 检查。")
        if confirm("在当前 SSH 终端显示第二域名私密订阅"):
            for label,name in subscription_targets(state):
                display_share(label,alias_subscription(state,alias,name),qr=qr)
        return
    if selected=="8":
        check_copied_subscription(state,subscription_targets(state))
        return
    if selected=="6":
        targets=subscription_targets(state)
        passed=check_subscription_delivery(state,targets)
        if len(targets)==1:
            print("当前无已验证的独立兼容订阅。如需生成，可选 7。")
        if passed and confirm("在当前 SSH 终端显示已通过本机检查的私密订阅地址"):
            qr=confirm("同时在本机终端生成二维码")
            for label,name in passed:
                display_share(label,subscription(state,name,external=True),qr=qr)
        return
    if not confirm("在当前 SSH 终端显示含秘密标识的订阅地址"):
        return
    name=state["client_name"]
    formats=(("智能识别 / 通用 URI Base64",None),("Mihomo / Clash Meta 完整配置","clash"),("sing-box JSON","json"),("Happ","happ"))
    for label,mode in (formats[int(selected)-1:int(selected)] if selected else formats):
        display_share(label,subscription(state,name,mode,external=True),qr=qr)
    if selected=="2":
        print("旧版 Clash 内核若报告不支持 hysteria2 等类型，请用 Mihomo 内核打开此完整配置。")
    if not selected and state.get("xray_verified") and state.get("xray_client"):
        display_share("v2rayNG/v2rayN HTTPS 订阅",subscription(state,state["xray_client"],external=True),qr=qr)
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
    if fed_nat_cfg_valid(state.get("fed_nat")):
        deny.add(state["fed_nat"]["port"])
    if ts:=state.get("tsubasa"):
        deny.add(ts["port"])
    deny.update(port for (_,port),items in snapshot.items() if any(re.search(r'"(?:sshd|sshd-session)"',detail) for _,detail in items))
    deny.update(state.get("strict_firewall",{}).get("ssh",[]))
    deny.update(entry["port"] for entry in state.get("ingress",{}).values())
    for name in ("remote_panel","store_admin","subscription_alias"):
        if state.get(name):
            deny.add(state[name]["port"])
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
    result=prompt_nat_ipv4_for_synced_state(result, context_label="同步")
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


def _parse_port_csv(raw):
    text = (raw or "").strip()
    if not text or text.lower() in ("none", "null", "clear", "-", "无"):
        return []
    parts = [x.strip() for x in text.split(",") if x.strip()]
    ports = []
    for item in parts:
        if not item.isascii() or not item.isdecimal() or not 1 <= int(item) <= 65535:
            raise Stop(f"端口无效：{item}")
        ports.append(int(item))
    return sorted(set(ports))


def _prompt_nat_ipv4_ports(default_tcp, default_udp):
    tcp_default = ",".join(map(str, sorted(set(default_tcp))))
    udp_default = ",".join(map(str, sorted(set(default_udp))))
    tcp_hint = "逗号分隔；回车沿用默认，输入 none 或 无 清空 TCP" if tcp_default else "逗号分隔；回车或输入 none 表示无"
    udp_hint = "逗号分隔；回车沿用默认，输入 none 或 无 清空 UDP" if udp_default else "逗号分隔；回车或输入 none 表示无"
    raw_tcp = ask(f"允许 IPv4 入站的 TCP 映射端口（{tcp_hint}）", tcp_default)
    raw_udp = ask(f"允许 IPv4 入站的 UDP 映射端口（{udp_hint}）", udp_default)
    return _parse_port_csv(raw_tcp), _parse_port_csv(raw_udp)


def _suggested_nat_ipv4_ports(state, *, include_panel=False):
    tcp = set()
    udp = set()
    if state.get("public") and state.get("sub_port"):
        tcp.add(int(state["sub_port"]))
    if include_panel and state.get("native_admin") and state.get("panel_port"):
        tcp.add(int(state["panel_port"]))
    for node in (state.get("access") or {}).values():
        if node.get("role") in ("direct", "domain"):
            if node.get("transport") in ("tcp", "both"):
                tcp.add(int(node["port"]))
            if node.get("transport") in ("udp", "both"):
                udp.add(int(node["port"]))
    return sorted(tcp), sorted(udp)


def prompt_nat_ipv4_for_synced_state(updated, *, context_label="同步"):
    """Unified NAT IPv4 first-time warning and missing-port authorization for 04->4 and 08->1->4."""
    if not (ipv6_enabled(updated) and not updated.get("address6")):
        return updated
    sug_tcp, sug_udp = _suggested_nat_ipv4_ports(updated, include_panel=False)
    cur_nat = updated.get("nat_ipv4") if isinstance(updated.get("nat_ipv4"), dict) else {}
    if cur_nat.get("enabled"):
        missing_tcp = sorted(set(sug_tcp) - set(cur_nat.get("tcp", [])))
        missing_udp = sorted(set(sug_udp) - set(cur_nat.get("udp", [])))
        if missing_tcp or missing_udp:
            print(f"[NAT IPv4 提醒] {context_label}后的端口中 TCP={missing_tcp}、UDP={missing_udp} 尚未列入 NAT IPv4 白名单。")
            if confirm(f"将上述{context_label}后的映射端口加入 NAT IPv4 入站兼容白名单"):
                updated = set_nat_ipv4_compat(
                    updated,
                    enabled=True,
                    tcp_ports=sorted(set(cur_nat.get("tcp", [])) | set(missing_tcp)),
                    udp_ports=sorted(set(cur_nat.get("udp", [])) | set(missing_udp)),
                )
        return updated
    print(f"[纯 IPv6 防火墙提醒] 当前主地址为 IPv6 且未开启 NAT IPv4 入站兼容，{context_label}后重载防火墙会在 IPv4 上丢弃上述端口。")
    if confirm("若本机使用 NAT IPv4 映射端口，是否同时开启 NAT IPv4 入站兼容并明确授权映射端口"):
        tcp_ports, udp_ports = _prompt_nat_ipv4_ports(sug_tcp, sug_udp)
        updated = set_nat_ipv4_compat(updated, enabled=True, tcp_ports=tcp_ports, udp_ports=udp_ports)
    return updated


def nat_ipv4_menu(state):
    if state.get("fed_nat"):
        raise Stop("独立 NAT 联邦入口正在准备/使用/停用；请先通过 05→14→11 退役，再调整 NAT 白名单。")
    if not (ipv6_enabled(state) and not state.get("address6")):
        print("当前主机不是「主地址纯 IPv6」部署模式，无需启用 NAT IPv4 映射兼容。")
        return state
    cur = state.get("nat_ipv4") if isinstance(state.get("nat_ipv4"), dict) else {}
    if cur.get("enabled"):
        print(f"当前 NAT IPv4 入站兼容：已启用 · 授权 TCP={cur.get('tcp', [])} · 授权 UDP={cur.get('udp', [])}")
    else:
        print("当前 NAT IPv4 入站兼容：未启用（纯 IPv6 模式会在 IPv4 上丢弃所有受管直连/订阅/面板端口）")
    action = menu_choice("1 启用或更新明确授权的 NAT IPv4 映射端口；2 关闭并恢复纯 IPv6 严格隔离；0 返回", range(3), 0)
    if action == "0":
        return state
    if action == "2":
        if not cur.get("enabled"):
            print("当前已为关闭状态。")
            return state
        if not confirm("关闭 NAT IPv4 入站兼容并恢复在 IPv4 上丢弃受管端口"):
            return state
        updated = set_nat_ipv4_compat(state, enabled=False)
        apply_port_change(state, updated)
        print("已关闭 NAT IPv4 入站兼容并重载 viazen_guard。")
        return updated
    sug_tcp, sug_udp = _suggested_nat_ipv4_ports(state, include_panel=False)
    cur_tcp = sorted(set(cur.get("tcp", [])) | set(sug_tcp)) if cur.get("enabled") else sug_tcp
    cur_udp = sorted(set(cur.get("udp", [])) | set(sug_udp)) if cur.get("enabled") else sug_udp
    print("提示：仅明确授权的映射端口允许通过 IPv4 入站；未授权端口与私网源管理请求仍会被拦截。输入 none 或 无 可清空单个协议。")
    tcp_ports, udp_ports = _prompt_nat_ipv4_ports(cur_tcp, cur_udp)
    updated = set_nat_ipv4_compat(state, enabled=True, tcp_ports=tcp_ports, udp_ports=udp_ports)
    print(f"计划授权 NAT IPv4 映射端口：TCP={updated['nat_ipv4']['tcp']}，UDP={updated['nat_ipv4']['udp']}")
    if not confirm("应用以上 NAT IPv4 映射端口白名单并重载 viazen_guard 防火墙"):
        return state
    apply_port_change(state, updated)
    print("已启用 NAT IPv4 入站兼容并重载 viazen_guard。")
    return updated


def port_center(state):
    choice=ask("1 查询监听和规则；2 端口建议；3 开放或关闭；4 从 S-UI 同步；5 备份；6 恢复；7 SSH 状态；8 Fail2ban 防爆破；9 NAT IPv4 映射端口兼容；0 返回",0)
    if choice=="9":
        nat_ipv4_menu(state)
        return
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
            print("Sub-Store HTTPS 管理 TCP",state.get("store_admin",{}).get("port","未启用"))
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
              "strict_firewall":state.get("strict_firewall"),"nat_ipv4":state.get("nat_ipv4")}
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
        restored_state = {**state, "port_rules": stored["port_rules"]}
        if "nat_ipv4" in stored:
            cur_nat = state.get("nat_ipv4")
            bak_nat = stored.get("nat_ipv4")
            if bak_nat != cur_nat:
                print(f"[NAT IPv4 差异] 当前配置：{cur_nat or '未启用'}；备份配置：{bak_nat or '未启用'}")
                if confirm("同时按该备份恢复 NAT IPv4 入站兼容配置"):
                    if bak_nat:
                        restored_state["nat_ipv4"] = json.loads(json.dumps(bak_nat))
                    else:
                        restored_state.pop("nat_ipv4", None)
        elif state.get("nat_ipv4", {}).get("enabled"):
            print("提示：该旧版端口备份不含 NAT IPv4 记录，将继续保留当前 NAT IPv4 映射白名单。")
        if confirm("恢复已校验的项目手工端口规则"):
            if snap!=listeners():
                raise Stop("发现监听变化，未恢复。")
            apply_port_change(state,restored_state)
    elif choice=="7":
        for line in output(["sshd","-T"]).splitlines():
            if line.startswith(("port ","permitrootlogin ","passwordauthentication ","pubkeyauthentication ","maxauthtries ")):
                print(line)
        print("Fail2ban", "运行中" if active("fail2ban.service") else "未运行")
        print("调整 SSH 登录前，先保留当前连接并用另一个会话测试新登录方式。")


def ssh_protection(*,automatic=False):
    mode="2" if automatic else ask("1 查看 SSH 封禁；2 启用保护；3 解除指定 IP 封禁；0 返回",1)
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
    if not automatic and not confirm(f"保留当前会话，豁免管理来源 {peer}，为 SSH {ssh_port} 安装登录失败保护"):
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


def confirm_firewall_trial(deadline):
    from select import select

    while True:
        remaining=deadline-time.monotonic()
        if remaining<=0:
            return False
        print(f"剩余 {int(remaining)+1} 秒。第二个 SSH 会话和服务确认可用后输入「确认」永久保存。"
              "回车无法替代确认，输入 0 立即回退：",end="",flush=True)
        if not select([sys.stdin],[],[],remaining)[0]:
            return False
        value=sys.stdin.readline()
        if not value or value.strip() in ("0","取消"):
            return False
        if value.strip()=="确认":
            if firewall_trial_confirmed(deadline):
                return True
            print("还没有收到第二个 SSH 会话的确认。请在新会话运行上方命令。")
            continue
        print("输入无效，可在原倒计时内重试。")


def ssh_connection():
    values=os.environ.get("SSH_CONNECTION","").split()
    try:
        if len(values)==4 and all(1<=int(values[i])<=65535 for i in (1,3)):
            return [str(ipaddress.ip_address(values[0])),values[1],str(ipaddress.ip_address(values[2])),values[3]]
    except ValueError:
        pass
    raise Stop("必须从实际 SSH 会话操作，并保留 SSH_CONNECTION。")


def firewall_trial_confirmed(deadline):
    try:
        trial=json.loads(TRIAL_STATE.read_text())
        ack=json.loads(TRIAL_STATE.with_suffix(".ack").read_text())
        return (time.monotonic()<deadline and trial["deadline"]==ack["deadline"]==deadline and
                trial["id"]==ack["id"] and ack.get("confirmed") is True)
    except (OSError,ValueError,KeyError):
        return False


def record_firewall_confirmation():
    require_root()
    second=ssh_connection()
    try:
        trial=json.loads(TRIAL_STATE.read_text())
    except (OSError,ValueError):
        raise Stop("没有正在进行的严格防护试用。") from None
    if trial["first"]==second:
        raise Stop("当前是启动试用的会话，请新开第二个 SSH 登录。")
    if time.monotonic()>=trial["deadline"] or not trial.get("live") or not active("viazen-guard-rescue.timer"):
        raise Stop("试用没有生效或已过期，请回到原窗口确认恢复状态。")
    trial["confirmed"]=True
    atomic(TRIAL_STATE.with_suffix(".ack"),json.dumps(trial))
    print("第二个 SSH 会话可用。请继续保留本窗口，到原窗口输入「确认」。")


def strict_guard(state,*,verify=None):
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
    reserved=[state["remote_panel"]["port"]] if state.get("remote_panel") else []
    if SUBSTATE.is_file() and (publication:=json.loads(SUBSTATE.read_text()).get("publication")):
        if active("viazen-aggregate.service"):
            reserved.append(publication["port"])
            print("保留正在运行的正式聚合 TCP 端口",publication["port"])
    value=ask("需要保留的其他 TCP 端口，逗号分隔；没有请直接回车")
    if value and any(not x.isascii() or not x.isdigit() or not 1<=int(x)<=65535 for x in value.split(",")):
        raise Stop("附加 TCP 端口输入无效。")
    extra=sorted(set(reserved+([int(x) for x in value.split(",")] if value else [])))
    if (SUBSTATE.is_file() and (publication:=json.loads(SUBSTATE.read_text()).get("publication"))
            and publication["port"] not in extra):
        raise Stop("请明确保留已经启用的独立聚合端口。")
    if not sys.stdin.isatty():
        raise Stop("默认拒绝试用需要交互式 SSH 终端和第二个 SSH 会话。")
    first=ssh_connection()
    if int(first[3]) not in ssh_ports:
        raise Stop("本 SSH 会话端口不在已确认监听中，已停止试用。")
    new={**state,"strict_firewall":{"ssh":ssh_ports,"extra_tcp":extra}}
    unit="viazen-guard-rescue"
    if active(unit+".timer") or active(unit+".service"):
        raise Stop("上一轮回退仍在运行，请等待完成再试用。")
    print("试用会继续保留：SSH TCP",ssh_ports,"、显式附加 TCP",extra)
    for label,p in (("官方普通及兼容订阅",state.get("sub_port") if state.get("public") else None),
                    ("官方 HTTPS 后台",state.get("panel_port") if state.get("native_admin") else None),
                    ("Sub-Store 管理",state.get("store_admin",{}).get("port")),
                    ("第二域名订阅",state.get("subscription_alias",{}).get("port"))):
        if p:
            print(label,"TCP",p)
    for item in state["access"].values():
        print(item["transport"].upper(),item["port"],
              {"cdn":"仅 Cloudflare 来源","tunnel":"仅本机 Tunnel"}.get(item["role"],"直连"))
    print("其余未允许的入站连接默认拒绝。请先准备新的 SSH 登录窗口和独立救援控制台。")
    print("试用开始后，从新 SSH 窗口以 root 执行 bash /usr/local/lib/viazen/viazen.sh confirm-firewall")
    print("只登录新窗口不会登记确认。命令成功后回到原窗口输入「确认」。")
    if not confirm("开始 90 秒试用；超时、取消或原会话中断时恢复试用前规则"):
        return
    armed=False
    committed=False
    original=GUARD.read_bytes()
    TRIAL_STATE.with_suffix(".ack").unlink(missing_ok=True)
    try:
        with tempfile.TemporaryDirectory(dir=BASE) as work:
            test=Path(work)/"trial.nft"
            atomic(test,make_guard(new))
            operation(["nft","--check","-f",test])
            atomic(TRIAL_RULES,original)
            operation(["nft","--check","-f",TRIAL_RULES],name="检查试用前的回退规则")
            deadline=time.monotonic()+90
            trial={"first":first,"deadline":deadline,"id":secrets.token_hex(16),"live":False}
            atomic(TRIAL_STATE,json.dumps(trial))
            armed=True
            operation(["systemd-run","--unit="+unit,"--on-active=90s","--timer-property=AccuracySec=1s",
                       "/usr/sbin/nft","-f",TRIAL_RULES],name="安排独立定时回退")
            if not active(unit+".timer"):
                raise Stop("未确认独立回退计时器，已停止试用。")
            operation(["nft","-f",test])
            trial["live"]=True
            atomic(TRIAL_STATE,json.dumps(trial))
        if not confirm_firewall_trial(deadline):
            print("未保存试用规则，正在恢复原规则。")
            return
        if verify:
            verify(state,ssh_ports)
        if time.monotonic()>=deadline or not active(unit+".timer"):
            raise Stop("试用已经超时，已保留原规则。")
        operation(["systemctl","stop",unit+".timer"],name="结束已通过确认的独立计时器")
        if active(unit+".service"):
            operation(["systemctl","stop",unit+".service"],name="等待已触发的回退任务退出")
        refresh_guard(new)
        save(new)
        committed=True
        print("默认拒绝策略已持久化。SSH 端口保持原值。")
    finally:
        if armed and not committed:
            operation(["nft","-f",TRIAL_RULES],name="恢复试用前防护规则")
            atomic(GUARD,original)
            save(state)
            operation(["systemctl","stop",unit+".timer",unit+".service"],check=False)
            print("已恢复试用前的 ViaZen 防护规则。")
        TRIAL_STATE.with_suffix(".ack").unlink(missing_ok=True)
        TRIAL_STATE.unlink(missing_ok=True)
        TRIAL_RULES.unlink(missing_ok=True)


def is_container():
    if shutil.which("systemd-detect-virt"):
        if operation(["systemd-detect-virt","--container","--quiet"],check=False).returncode==0:
            return True
    if Path("/.dockerenv").exists() or Path("/run/.containerenv").exists():
        return True
    try:
        sd_container = Path("/run/systemd/container")
        if sd_container.is_file() and sd_container.read_text(encoding="utf-8", errors="ignore").strip():
            return True
    except OSError:
        pass
    try:
        env_raw = Path("/proc/1/environ").read_bytes()
        if any(item.startswith(b"container=") and len(item) > 10 for item in env_raw.split(b"\x00")):
            return True
    except OSError:
        pass
    try:
        cg_raw = Path("/proc/1/cgroup").read_text(encoding="utf-8", errors="ignore").lower()
        if any(tok in cg_raw for tok in ("/lxc", "docker", "containerd", "kubepods", "libpod")):
            return True
    except OSError:
        pass
    if Path("/proc/vz").exists() and not Path("/proc/bc").exists():
        return True
    return False


def bbr(*,automatic=False):
    require_root()
    # Container sysctls may be read-only or absent; the host controls TCP tuning.
    # Do not try modprobe/sysctl writes or disturb existing ViaZen backups in LXC.
    if is_container():
        observed=[]
        for key in ("net.ipv4.tcp_congestion_control","net.core.default_qdisc"):
            try:
                observed.append(output(["sysctl","-n",key]) or "未能读取")
            except (Stop,OSError):
                observed.append("未能读取")
        print(f"[跳过] 容器/LXC 共享宿主机内核，保留当前 TCP 策略（{observed[0]}/{observed[1]}）；请由宿主管理 BBR。")
        if automatic:
            atomic(BASE/"bbr-container-skipped"," ".join(observed)+"\n")
        return
    now=output(["sysctl","-n","net.ipv4.tcp_congestion_control"])
    qdisc=output(["sysctl","-n","net.core.default_qdisc"])
    print("当前 TCP 拥塞控制",now,"默认 qdisc",qdisc,"。此操作不改变 QUIC 自身拥塞控制。")
    original=BASE/"bbr-original.json"
    skipped_marker=BASE/"bbr-container-skipped"
    persistent=Path("/etc/sysctl.d/91-viazen-bbr.conf")
    choice="3" if automatic else ask("1 使用 BBR + fq，2 恢复，3 启用并持久化，0 返回",0)
    if choice in ("1","3"):
        if now=="bbr" and qdisc=="fq" and choice=="1":
            print("当前已生效，无需重复修改。")
            return
        if not automatic and not confirm("更改这两项 TCP 默认值（立即生效，不重启）"):
            return
        if choice=="3" and persistent.exists() and not original.exists():
            raise Stop("发现现有同名 sysctl 文件，未覆盖。")
        available=["sysctl","-n","net.ipv4.tcp_available_congestion_control"]
        if "bbr" not in output(available).split():
            if loader:=shutil.which("modprobe"):
                operation([loader,"tcp_bbr"],name="加载系统内核自带的 BBR 模块",check=False)
            if "bbr" not in output(available).split():
                if automatic and is_container():
                    atomic(skipped_marker,f"{now} {qdisc}\n")
                    print(f"[跳过] 容器/LXC 共享宿主机内核，跳过容器内 BBR 修改（保持宿主机当前策略：{now}/{qdisc}）。")
                    return
                raise Stop("当前内核或 VPS 权限无法启用 BBR。现有网络参数保持原值。")
        had_original=original.exists()
        if not had_original: atomic(original,json.dumps([now,qdisc]))
        try:
            operation(["sysctl","-w","net.core.default_qdisc=fq","net.ipv4.tcp_congestion_control=bbr"])
        except Stop:
            operation(["sysctl","-w","net.core.default_qdisc="+qdisc,"net.ipv4.tcp_congestion_control="+now],check=False)
            if automatic and is_container():
                if not had_original and original.exists():
                    original.unlink()
                atomic(skipped_marker,f"{now} {qdisc}\n")
                print(f"[跳过] 容器/LXC 共享宿主机内核，跳过容器内 BBR 修改（保持宿主机当前策略：{now}/{qdisc}）。")
                return
            raise
        if skipped_marker.exists():
            skipped_marker.unlink()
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


def bbr_ready():
    # Deployment checkpoint: established container skip must precede any sysctl reads.
    if is_container():
        return (BASE/"bbr-container-skipped").is_file()
    try:
        return output(["sysctl","-n","net.ipv4.tcp_congestion_control","net.core.default_qdisc"]).split()==["bbr","fq"]
    except (Stop,OSError):
        return False


def read_sui_actual_ports(db_path=None):
    """Read actual webPort, subPort, paths, and inbound listen_ports from s-ui.db strictly read-only."""
    path = Path(db_path) if db_path is not None else (DB / "s-ui.db")
    if not path.is_file() or path.is_symlink():
        return {}
    result = {"panel_port": None, "sub_port": None, "panel_path": None, "sub_path": None, "inbounds": {}}
    try:
        with contextlib.closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)) as db:
            for key, val in db.execute("SELECT key, value FROM settings WHERE key IN ('webPort','subPort','webPath','subPath')"):
                if key == "webPort" and str(val).isdigit():
                    result["panel_port"] = int(val)
                elif key == "subPort" and str(val).isdigit():
                    result["sub_port"] = int(val)
                elif key == "webPath" and isinstance(val, str):
                    result["panel_path"] = val.strip("/")
                elif key == "subPath" and isinstance(val, str):
                    result["sub_path"] = val.strip("/")
            try:
                for tag, lp in db.execute("SELECT tag, listen_port FROM inbounds"):
                    if isinstance(tag, str) and tag and lp is not None and str(lp).isdigit():
                        result["inbounds"][tag] = int(lp)
            except sqlite3.Error:
                pass
    except sqlite3.Error:
        return {}
    return result


def check_port_consistency(state, *, db_path=None, sockets=None, guard_path=None):
    """Compare ViaZen state, actual s-ui.db ports, listeners, and firewall rules; return drift list."""
    actual = read_sui_actual_ports(db_path)
    if not actual:
        return []
    drifts = []
    if actual.get("panel_port") and actual["panel_port"] != state.get("panel_port"):
        drifts.append({
            "kind": "panel_port",
            "tag": "S-UI 面板端口",
            "recorded": state.get("panel_port"),
            "actual": actual["panel_port"],
            "message": f"S-UI 实际面板端口 {actual['panel_port']} 与 ViaZen 记录 {state.get('panel_port')} 不一致",
        })
    if actual.get("sub_port") and actual["sub_port"] != state.get("sub_port"):
        drifts.append({
            "kind": "sub_port",
            "tag": "S-UI 订阅端口",
            "recorded": state.get("sub_port"),
            "actual": actual["sub_port"],
            "message": f"S-UI 实际订阅端口 {actual['sub_port']} 与 ViaZen 记录 {state.get('sub_port')} 不一致",
        })
    db_inbounds = actual.get("inbounds") or {}
    for tag, item in (state.get("access") or {}).items():
        if tag in db_inbounds and db_inbounds[tag] != item.get("port"):
            drifts.append({
                "kind": "inbound",
                "tag": tag,
                "recorded": item.get("port"),
                "actual": db_inbounds[tag],
                "message": f"入站 {tag} 实际端口 {db_inbounds[tag]} 与 ViaZen 记录 {item.get('port')} 不一致",
            })
    gpath = Path(guard_path) if guard_path is not None else GUARD
    if gpath.is_file() and not gpath.is_symlink() and state.get("strict_firewall"):
        gtext = gpath.read_text(encoding="utf-8", errors="ignore")
        for label, enabled, p in (
            ("panel_port", bool(state.get("native_admin") and not state.get("admin_locked")), actual.get("panel_port") or state.get("panel_port")),
            ("sub_port", bool(state.get("public")), actual.get("sub_port") or state.get("sub_port")),
        ):
            if enabled and p and not re.search(rf"\b{p}\b", gtext):
                drifts.append({
                    "kind": "firewall",
                    "tag": label,
                    "recorded": None,
                    "actual": p,
                    "message": f"严格防火墙规则中未包含实际端口 {p}（{label}）",
                })
    if sockets is not None:
        for label, p in (("面板端口", actual.get("panel_port")), ("订阅端口", actual.get("sub_port"))):
            if p and ("tcp", p) not in sockets:
                drifts.append({
                    "kind": "listener",
                    "tag": label,
                    "recorded": p,
                    "actual": p,
                    "message": f"S-UI 实际{label} TCP {p} 当前未在本机监听",
                })
    return drifts


def reconcile_sui_ports(state, *, db_path=None):
    """Inspect actual S-UI DB ports and optionally synchronize ViaZen state + firewall rules."""
    actual = read_sui_actual_ports(db_path)
    if not actual:
        raise Stop("未读取到有效的 S-UI 数据库端口记录。")
    drifts = check_port_consistency(state, db_path=db_path, sockets=listeners())
    print(f"ViaZen 记录：面板 {state.get('panel_port')}，订阅 {state.get('sub_port')}")
    print(f"S-UI 实际：面板 {actual.get('panel_port')}，订阅 {actual.get('sub_port')}")
    if not drifts:
        print("S-UI 实际面板、订阅及入站端口与 ViaZen 状态及防火墙一致。")
        return state
    for item in drifts:
        print("  [差异]", item["message"])
    if not confirm("将 ViaZen 记录的端口与防火墙规则同步为 S-UI 当前实际端口"):
        return state
    updated = json.loads(json.dumps(state))
    if actual.get("panel_port"):
        updated["panel_port"] = actual["panel_port"]
    if actual.get("sub_port"):
        updated["sub_port"] = actual["sub_port"]
    if actual.get("panel_path"):
        updated["panel_path"] = actual["panel_path"]
    if actual.get("sub_path"):
        updated["sub_path"] = actual["sub_path"]
    db_inbounds = actual.get("inbounds") or {}
    for tag, item in (updated.get("access") or {}).items():
        if tag in db_inbounds:
            item["port"] = db_inbounds[tag]
            if tag in (updated.get("plan") or {}):
                updated["plan"][tag] = db_inbounds[tag]
    updated = prompt_nat_ipv4_for_synced_state(updated, context_label="端口核对同步")
    apply_port_change(state, updated)
    print("已同步 ViaZen 端口记录并重载 viazen_guard 防火墙规则。")
    return updated


def ddns_conf_path():
    return BASE / "ddns.json"


def ddns_token_path():
    return BASE / "ddns-cf.token"


class _IPv4HTTPSHandler(urllib.request.HTTPSHandler):
    def https_open(self, req):
        def connect(host_name, **kwargs):
            conn = http.client.HTTPSConnection(host_name, **kwargs)
            def _create(address, timeout=socket._GLOBAL_DEFAULT_TIMEOUT, source_address=None):
                h, p = address
                last_err = None
                for af, socktype, proto, _, sa in socket.getaddrinfo(h, p, socket.AF_INET, socket.SOCK_STREAM):
                    s = socket.socket(af, socktype, proto)
                    try:
                        if timeout is not socket._GLOBAL_DEFAULT_TIMEOUT:
                            s.settimeout(timeout)
                        if source_address:
                            s.bind(source_address)
                        s.connect(sa)
                        return s
                    except OSError as exc:
                        last_err = exc
                        s.close()
                raise last_err or OSError("IPv4 address unavailable")
            conn._create_connection = _create
            return conn
        return self.do_open(connect, req, context=self._context)


def detect_public_ipv4(*, endpoints=None, timeout=6):
    """Detect current global public IPv4 via HTTPS IPv4-only endpoints without proxies or redirects."""
    urls = endpoints or (
        "https://api.ipify.org",
        "https://ipv4.icanhazip.com",
        "https://checkip.amazonaws.com",
    )
    opener = urllib.request.build_opener(
        urllib.request.ProxyHandler({}),
        NoRedirect(),
        _IPv4HTTPSHandler(context=ssl.create_default_context()),
    )
    for url in urls:
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "ViaZen-DDNS/2.0"})
            with opener.open(req, timeout=timeout) as resp:
                raw = resp.read(128).decode("ascii", errors="ignore").strip()
            candidate = valid_ip(raw, 4)
            if candidate and ipaddress.IPv4Address(candidate).is_global:
                return candidate
        except (OSError, ValueError, Stop, http.client.HTTPException):
            continue
    raise Stop("无法探测当前公网 IPv4 地址（仅支持全局公网 IPv4）。")


def ddns_upsert_a_record(token, zone_id, hostname, ip, *, ttl=120):
    """Create or update a single grey-cloud (proxied=False) IPv4 A record without touching AAAA records."""
    h = host(hostname)
    protect_domain(h)
    ip4 = valid_ip(ip, 4)
    if not ip4 or not ipaddress.IPv4Address(ip4).is_global:
        raise Stop("DDNS 仅接受全局公网 IPv4 地址。")
    records = cloudflare(token, "GET", f"zones/{zone_id}/dns_records?type=A&name={urllib.parse.quote(h, safe='')}") or []
    payload = {"type": "A", "name": h, "content": ip4, "ttl": int(ttl), "proxied": False}
    if records:
        rec = records[0]
        if rec.get("content") == ip4 and rec.get("proxied") is False:
            return "unchanged"
        cloudflare(token, "PUT", f"zones/{zone_id}/dns_records/{rec['id']}", payload)
        return "updated"
    cloudflare(token, "POST", f"zones/{zone_id}/dns_records", payload)
    return "created"


def ddns_sync_once(state=None, *, force=False, ip=None, token=None):
    """Run one idempotent Cloudflare grey-cloud A-record DDNS sync cycle."""
    cpath = ddns_conf_path()
    if not cpath.is_file() or cpath.is_symlink():
        raise Stop("尚未配置 ViaZen Cloudflare 动态 IPv4 DDNS（见菜单 07 → 6）。")
    cfg = json.loads(cpath.read_text(encoding="utf-8"))
    zone = host(cfg["zone"])
    protect_domain(zone)
    hosts = [host(item) for item in (cfg.get("hosts") or []) if str(item).strip()]
    if not hosts:
        raise Stop("DDNS 未配置需要更新的主机名。")
    for h in hosts:
        if h != zone and not h.endswith("." + zone):
            raise Stop(f"DDNS 主机名 {h} 不属于已授权主域 {zone}。")
        protect_domain(h)
    current_ip = valid_ip(ip, 4) if ip is not None else detect_public_ipv4()
    if not current_ip or not ipaddress.IPv4Address(current_ip).is_global:
        raise Stop("探测到的 IPv4 不是有效公网地址。")
    now = int(time.time())
    if not force and cfg.get("last_ip") == current_ip and (now - int(cfg.get("last_checked") or 0)) < 3600:
        return {"ip": current_ip, "changed": False, "skipped": True, "actions": {}}
    tok = token
    if not tok:
        raw_tok = private_record(ddns_token_path(), limit=2048)
        if not raw_tok:
            raise Stop("DDNS Token 文件缺失或权限不安全，请在菜单 07 → 6 重新配置。")
        tok = raw_tok.strip()
    zone_id = cfg.get("zone_id")
    if not zone_id:
        zones = cloudflare(tok, "GET", f"zones?name={urllib.parse.quote(zone, safe='')}") or []
        if not zones:
            raise Stop(f"Cloudflare 中未找到区域 {zone}。")
        zone_id = zones[0]["id"]
        cfg["zone_id"] = zone_id
    nat_state=state if state is not None else (json.loads(STATE.read_text()) if STATE.is_file() else {})
    if fed_nat_cfg_valid(nat:=nat_state.get("fed_nat")):
        nat_host=nat["domain"]
        if nat_host not in hosts:
            raise Stop("NAT 联邦依赖的 DDNS 主机已丢失，拒绝自动重配置。")
        rr=cloudflare(tok,"GET",f"zones/{zone_id}/dns_records?name={urllib.parse.quote(nat_host,safe='')}") or []
        addr_rr=[r for r in rr if r.get("type") in ("A","AAAA","CNAME")]
        if len(addr_rr)!=1 or addr_rr[0].get("type")!="A" or addr_rr[0].get("proxied") is not False:
            raise Stop("NAT 联邦 DDNS 记录不再是唯一灰云 A，停止更新以保留原有记录。")
    ttl = int(cfg.get("ttl") or 120)
    actions = {}
    for h in hosts:
        actions[h] = ddns_upsert_a_record(tok, zone_id, h, current_ip, ttl=ttl)
    changed = any(act in ("created", "updated") for act in actions.values())
    cfg["last_ip"] = current_ip
    cfg["last_checked"] = now
    atomic(cpath, json.dumps(cfg, indent=2), 0o600)
    return {"ip": current_ip, "changed": changed, "skipped": False, "actions": actions}


def ddns_install_timer():
    unit_dir = Path("/etc/systemd/system")
    atomic(unit_dir / "viazen-ddns.service", f"""[Unit]
Description=ViaZen Cloudflare IPv4 Grey-Cloud DDNS Sync
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=/usr/bin/env bash {SCRIPT} ddns-sync
""", 0o644)
    atomic(unit_dir / "viazen-ddns.timer", """[Unit]
Description=Run ViaZen Cloudflare IPv4 DDNS every 5 minutes
[Timer]
OnBootSec=1min
OnUnitActiveSec=5min
RandomizedDelaySec=20s
Persistent=true
[Install]
WantedBy=timers.target
""", 0o644)
    operation(["systemctl", "daemon-reload"])
    operation(["systemctl", "enable", "--now", "viazen-ddns.timer"], name="启用 DDNS 定时同步")


def ddns_disable():
    if STATE.is_file() and json.loads(STATE.read_text()).get("fed_nat"):
        raise Stop("请先通过 05→14→11 退役 NAT 联邦入口，再禁用 DDNS。")
    operation(["systemctl", "disable", "--now", "viazen-ddns.timer"], check=False)
    for name in ("viazen-ddns.timer", "viazen-ddns.service"):
        (Path("/etc/systemd/system") / name).unlink(missing_ok=True)
    operation(["systemctl", "daemon-reload"], check=False)
    ddns_token_path().unlink(missing_ok=True)
    ddns_conf_path().unlink(missing_ok=True)


def ddns_menu(state):
    if state.get("fed_nat"):
        print("NAT 联邦入口使用本机 DDNS；只允许查看与手动同步，不能重配置或禁用。")
    print("\nCloudflare 动态 IPv4 DDNS（仅灰云 A 记录，不影响静态 AAAA）")
    cpath = ddns_conf_path()
    if cpath.is_file() and not cpath.is_symlink():
        cfg = json.loads(cpath.read_text(encoding="utf-8"))
        print("当前状态：已配置 · 主机：", "、".join(cfg.get("hosts") or []),
              "· 最近公网 IPv4：", cfg.get("last_ip") or "未知",
              "· 定时任务：", "运行中" if active("viazen-ddns.timer") else "未运行")
    else:
        print("当前状态：未启用（固定 IP 主机无需开启，动态 NAT IPv4 如家宽 LXC 按需启用）")
    choice = menu_choice("1 启用或更新灰云 A 记录 DDNS，2 立即同步一次，3 停用并清除 DDNS 凭据，0 返回", range(4), 0)
    if choice == "0":
        return
    if choice == "3":
        if confirm("停用 viazen-ddns.timer 并删除本机 DDNS 配置与 Token"):
            ddns_disable()
            print("已停用并清除 DDNS 配置。")
        return
    if choice == "2":
        res = ddns_sync_once(state, force=True)
        print(f"同步完成 · 公网 IPv4：{res['ip']} · 记录结果：", ", ".join(f"{k}={v}" for k, v in res["actions"].items()) or "无")
        return
    if state.get("fed_nat"):
        raise Stop("请先通过 05→14→11 退役 NAT 联邦入口，再重配置 DDNS。")
    zone = state.get("zone") or ask("Cloudflare 主域名（如 example.com）")
    zone = host(zone)
    protect_domain(zone)
    defaults = [h for h in (state.get("domain"), sub_host(state)) if h and (h == zone or h.endswith("." + zone))]
    raw_hosts = ask("要自动刷新灰云 A 记录的域名（逗号分隔，默认不含后台域名）", ",".join(dict.fromkeys(defaults)))
    hosts = [host(x.strip()) for x in raw_hosts.split(",") if x.strip()]
    if not hosts or any(h != zone and not h.endswith("." + zone) for h in hosts):
        raise Stop("所有 DDNS 主机名必须属于主域名 " + zone + "。")
    for h in hosts:
        protect_domain(h)
    tok = cloudflare_token(zone)
    atomic(ddns_token_path(), tok + "\n", 0o600)
    atomic(cpath, json.dumps({"zone": zone, "hosts": hosts, "ttl": 120}, indent=2), 0o600)
    try:
        res = ddns_sync_once(state, force=True, token=tok)
    except Exception:
        ddns_token_path().unlink(missing_ok=True)
        raise
    ddns_install_timer()
    print(f"DDNS 已启用并首次验证通过 · IPv4：{res['ip']} · 结果：", ", ".join(f"{k}={v}" for k, v in res["actions"].items()))


def diagnostics(state):
    status()
    observed=dns_addresses(state["domain"])
    print("DNS", "、".join(sorted(observed)) if observed else "无结果")
    print("本机端口",sorted(used_ports().intersection({state["panel_port"],state["sub_port"],*state["plan"].values()})))
    port_drifts=check_port_consistency(state,sockets=listeners())
    if port_drifts:
        print("[端口一致性提醒] 发现以下差异（可到菜单 04 → 4 同步）：")
        for d in port_drifts:
            print("  -", d["message"])
    if active("s-ui.service"):
        egress=service_account_egress_check(ACCOUNT)
        if egress.get("dns_ok") and egress.get("https_ok"):
            print(f"服务账号 {ACCOUNT} 出站校验 [通过] · DNS {len(egress['addrs'])} 条 · HTTPS {egress['status']} · {egress['ms']}ms")
        else:
            print(f"服务账号 {ACCOUNT} 出站校验 [异常] · DNS={'通过' if egress.get('dns_ok') else '失败'} · HTTPS={'通过' if egress.get('https_ok') else '失败'} · {egress.get('error','')}")
            print("  提示：若系统 DNS 位于 100.64.0.0/10 或私有网段，请重载 ViaZen 防火墙规则（菜单 04 → 4 或重新升级入口）。")
    if state.get("public"):
        exports=read_node_exports(state)
        nodes,links,unchecked=exports
        print("本机受信 HTTPS 返回",len(links),"条基本参数通过的 URI，",unchecked,"条未检查类型")
        if state["plan"] and confirm("只读核对现有受管入站、认证、TLS 及官方订阅参数"):
            panel=Panel(state,use_initial=True)
            users=[row for row in panel.rows("clients") if row.get("enable") and row.get("name")==state["client_name"]]
            if len(users)!=1:
                raise Stop("未找到唯一启用的官方订阅用户。请在 S-UI 核对。")
            identifier=users[0]["id"]
            config=panel.call(f"clients?id={identifier}")["clients"][0]["config"]
            profiles={item["id"]:item for item in panel.rows("tls")}
            installed={row["tag"]:row for row in panel.rows("inbounds")}
            supported={kind for _,kind,_ in NAMES.values()}
            for tag in sorted(state["plan"]):
                row=installed.get(tag)
                if not row or not row.get("enable") or row["id"] not in users[0]["inbounds"]:
                    print(tag,"待核对：入站不存在、停用或缺少订阅用户关联。")
                    continue
                if row["type"] not in supported:
                    print(tag,"该协议不在当前 ViaZen 参数检查范围内。请从官方面板核对。")
                    continue
                try:
                    check_node_exports(panel.inbound(row["id"]),config,profiles,exports)
                except (Stop,ValueError,KeyError,TypeError,AttributeError) as error:
                    print(tag,"待核对：",str(error) if isinstance(error,Stop) else "官方参数结构不符。")
                else:
                    print(tag,"入站与官方输出参数一致；实际连接待测。")
            print("若有差异，请先记录入站 ID 和异常字段，在 S-UI 只修实际故障对象。此检查未写配置。")
        sockets=listeners()
        for node in nodes:
            if node.get("type") not in ("hysteria2","tuic"):
                continue
            p=node.get("server_port")
            tls=node.get("tls",{})
            print(node["type"],p,"UDP 本机监听" if ("udp",p) in sockets else "UDP 本机未监听",
                  "TLS 身份",tls.get("server_name") or node.get("server") or "缺少",
                  "认证字段", "已提供" if node.get("password") and (node["type"]!="tuic" or node.get("uuid")) else "缺少")
        print("在客户端网络分别验证 UDP、实际握手及业务传输。云安全组需核对同一 UDP 端口。NaiveProxy 延迟需以实际客户端测量。")
    print("磁盘可用 MiB",shutil.disk_usage("/").free//1024**2,"TCP 拥塞控制",output(["sysctl","-n","net.ipv4.tcp_congestion_control"]))
    print("TCP 和 UDP、公网入口、客户端 DNS 及不同 Wi-Fi/移动网络请分开验收。")
    print("如果客户端解析节点域名得到 198.18.0.0/15 等 Fake-IP，"
          "请在该客户端网络核对上游 DNS 与节点连接的直连规则，并在独立网络对照。")


def network_check():
    status()
    mem=Path("/proc/meminfo").read_text().splitlines()[:3]
    print("内存", " ".join(mem),"磁盘可用 MiB",shutil.disk_usage("/").free//1024**2)
    print("TCP",output(["sysctl","-n","net.ipv4.tcp_congestion_control"]),"qdisc",output(["sysctl","-n","net.core.default_qdisc"]))
    print("实际线路体验请在使用节点的同一网络测量。此 HTTPS 检测限速 128 KiB/s，结果用于连通性和传输诊断。")
    url=ask("可选：输入获准下载的公开 HTTPS 测试资源，回车退出")
    if not url:
        return
    target=urllib.parse.urlsplit(url)
    if target.scheme!="https" or target.username or target.password or target.query or target.fragment or not target.hostname:
        raise Stop("请选择不含凭据或查询参数的 HTTPS 静态文件。")
    name=host(target.hostname)
    p=target.port or 443
    if ask("检测位置：1 本机；2 为客户端生成 CDN 单次检测命令",1)=="2":
        if p not in (443,*CDN_PORTS):
            raise Stop("该端口不是受支持的 Cloudflare HTTPS 端口。")
        address=min(verify_edge_dns(name,cloud_nets()),key=lambda value:(ipaddress.ip_address(value).version,value))
        flags=["curl","-q","-fsS","--proto","=https","--max-time","12","--limit-rate","128K","--range","0-2097151",
               "--resolve",f"{name}:{p}:{url_host(address)}","-o","/dev/null","-w",
               "https=%{http_code} tcp=%{time_connect} tls=%{time_appconnect} first=%{time_starttransfer} bytes=%{size_download} Bps=%{speed_download}\n",
               "--",url]
        print("在实际客户端的 Bash 终端执行。吞吐为限速样本。")
        print(shlex.join(flags))
        return
    addresses=dns_addresses(name)
    if not addresses or any(not ipaddress.ip_address(a).is_global for a in addresses):
        raise Stop("测试资源必须解析到公网。")
    address=sorted(addresses)[0]
    if not confirm("从当前 VPS 测试一次 HTTPS 静态文件，最多 2 MiB、12 秒"):
        return
    r=operation(["curl","-q","--fail","--silent","--noproxy","*","--proto","=https","--max-time","12",
                 "--max-filesize","2097152","--limit-rate","128K","--range","0-2097151","--resolve",
                 f"{name}:{target.port or 443}:{url_host(address)}","-o",os.devnull,"-w",
                 "HTTP %{http_code} / TCP %{time_connect}s / TLS %{time_appconnect}s / 到首字节 %{time_starttransfer}s / %{size_download} bytes / %{speed_download} B/s",
                 "--",url],check=False,timeout=16)
    print(r.stdout.decode("ascii","replace"),"curl 返回码",r.returncode)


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
SUB_NATIVE_NAIVE="""function operator(proxies, platform, context) {
    for (const raw of context.raw || []) {
        if (typeof raw !== 'string') continue;
        const text = raw.includes('://') ? raw : b64d(raw.replace(/\\s+/g, ''));
        for (const line of text.split(/\\r?\\n/)) {
            if (!line.startsWith('naive+https://')) continue;
            try {
                const url = new URL(line);
                const options = url.searchParams;
                const port = Number(url.port);
                const server = url.hostname.replace(/^\\[|\\]$/g, '');
                if (!url.username || !url.password || !server || !port || url.pathname) continue;
                if (options.get('padding') !== '1' || options.has('insecure') ||
                    [...options.keys()].some(key => !['peer','alpn','padding','tfo'].includes(key))) continue;
                const alpn = options.get('alpn');
                const tfo = options.get('tfo');
                if ((alpn && alpn !== 'h2') || (tfo && !['0','1'].includes(tfo))) continue;
                const node = {
                    type: 'naive', name: decodeURIComponent(url.hash.slice(1)) || `${server}:${port}`,
                    server, port, username: decodeURIComponent(url.username), password: decodeURIComponent(url.password),
                    sni: options.get('peer') || server, 'skip-cert-verify': false,
                };
                // Cronet negotiates ALPN itself, as in S-UI's Naive JSON output.
                if (tfo === '1') node.tfo = true;
                proxies.push(...ProxyUtils.parse(JSON.stringify(node)));
            } catch (_) {
                // Keep the other nodes when a single line cannot be parsed.
            }
        }
    }
    return proxies;
}"""
SUB_EXACT_DUPLICATES=r"""function operator(proxies) {
    const seen = new Set();
    const deduped = proxies.filter(proxy => {
        const {name, _subName, _subDisplayName, _collectionName, _collectionDisplayName, ...config} = proxy;
        const key = JSON.stringify(config, (_, value) => {
            if (!value || typeof value !== 'object' || Array.isArray(value)) return value;
            return Object.fromEntries(Object.keys(value).sort().map(field => [field, value[field]]));
        });
        if (seen.has(key)) return false;
        seen.add(key);
        return true;
    });
    const safeLabel = p => {
        let raw = String((p && (p._subDisplayName || p._subName)) || '').trim();
        raw = raw.replace(/https?:\/\/\S+/gi, '').replace(/[?&#]\S*/g, '').replace(/^(?:airport|vps-local|vps-fed|vps|uri)-/i, '').replace(/[\[\]\r\n]/g, '').trim();
        return raw.slice(0, 18) || 'SUB';
    };
    const nameSources = new Map();
    for (const p of deduped) {
        const nm = String((p && p.name) || '').trim();
        const src = String((p && p._subName) || '');
        if (!nameSources.has(nm)) nameSources.set(nm, new Set());
        nameSources.get(nm).add(src);
    }
    const perSourceCount = new Map();
    const usedFinal = new Set();
    return deduped.map(p => {
        const nm = String((p && p.name) || '').trim() || 'Node';
        const src = String((p && p._subName) || '');
        const crossConflict = (nameSources.get(nm) && nameSources.get(nm).size > 1);
        const base = crossConflict ? `[${safeLabel(p)}] ${nm}` : nm;
        const sk = src + '\0' + base;
        const idx = (perSourceCount.get(sk) || 0) + 1;
        perSourceCount.set(sk, idx);
        let finalName = idx > 1 ? `${base} #${idx}` : base;
        let bump = idx;
        while (usedFinal.has(finalName)) {
            bump += 1;
            finalName = `${base} #${bump}`;
        }
        usedFinal.add(finalName);
        return finalName === p.name ? p : { ...p, name: finalName };
    });
}"""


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
        except (OSError,ValueError,http.client.HTTPException):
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
    return cached_release(url,digest,cap).read_bytes()


def substore_share_bundle(bundle):
    # The pinned Node bundle uses cy/Y1 for consuming/looking up a share token.
    # Preserve its data and exporters. Replace only the merged share middleware.
    start=br'let n=decodeURIComponent(e._parsedUrl.pathname)||"/";if(be_merge&&e.path.startsWith("/share/")&&e.query.token){'
    end=b'let s=_N(e.path,"/",!1);if(mergedFrontend'
    share_spec_js=json.dumps(_mihomo_dynamic_spec(),ensure_ascii=True).encode("ascii")
    render_js=_MIHOMO_GROUPS_JS.encode("utf-8")
    replacement=b'''if(be_merge && /^\\/share\\/(sub|col|file)(\\/|$)/.test(e.path)) {
        if (e.method !== "GET" && e.method !== "HEAD") return t.status(405).end();
        const isFile = /^\\/share\\/file(\\/|$)/.test(e.path);
        const match = isFile
            ? /^\\/share\\/(file)\\/([^/?]+)\\?([^#]+)$/.exec(e.originalUrl)
            : /^\\/share\\/(sub|col)\\/([^/?]+)(?:\\/([A-Za-z0-9-]+))?\\?([^#]+)$/.exec(e.originalUrl);
        if (!match) return t.status(404).end();
        const type = match[1];
        const encodedName = match[2];
        const pathTarget = isFile ? "" : (match[3] || "");
        const query = isFile ? match[3] : match[4];
        let token = "", target = "", queryVariant = "";
        if (isFile) {
            const fm = /^token=([A-Za-z0-9_-]{21,96})$/.exec(query);
            if (!fm) return t.status(404).end();
            token = fm[1];
        } else {
            const standard = /^token=([A-Za-z0-9_-]{21,96})(?:&(?:target=([A-Za-z0-9-]+)|variant=(standard|chain)))?$/.exec(query);
            const targetFirst = standard ? null : /^target=([A-Za-z0-9-]+)&token=([A-Za-z0-9_-]{21,96})$/.exec(query);
            const variantFirst = (standard || targetFirst) ? null : /^variant=(standard|chain)&token=([A-Za-z0-9_-]{21,96})$/.exec(query);
            if (!standard && !targetFirst && !variantFirst) return t.status(404).end();
            token = standard ? standard[1] : (targetFirst ? targetFirst[2] : variantFirst[2]);
            const queryTarget = standard ? (standard[2] || "") : (targetFirst ? targetFirst[1] : "");
            queryVariant = standard ? (standard[3] || "") : (variantFirst ? variantFirst[1] : "");
            target = pathTarget || queryTarget || "";
            const allowed = ["V2Ray","URI","ClashMeta","Clash","Shadowrocket","Stash","Surge","Loon","QX","sing-box","JSON"];
            if ((pathTarget && queryTarget) || (target && queryVariant) || (target && !allowed.includes(target))) return t.status(404).end();
        }
        let name;
        try { name = decodeURIComponent(encodedName); } catch { return t.status(404).end(); }
        const encoding = encodedName.replace(/%[0-9a-f]{2}/gi, escape =>
            /^%(21|27|28|29|2A)$/i.test(escape) ? decodeURIComponent(escape) : escape.toUpperCase());
        if (encodeURIComponent(name) !== encoding || /[\\/\\\\\\x00-\\x1f\\x7f]|%[0-9a-f]{2}/i.test(name) || name === "." || name === "..") {
            return t.status(404).end();
        }
        const identity = { token, type, name };
        const share = e.method === "HEAD" ? Y1(identity) : cy(identity);
        if (!share) return t.status(404).end();
        e.subStoreShareToken = share;
        if (!isFile) {
            const agent = e.headers["user-agent"] || "";
            const fullMihomo = /\\b(?:clash-verge(?:-rev)?|clashmetaforandroid|clashforandroid|clashmeta|flclash|clash-nyanpasu|clashnyanpasu|mihomo[.-]party|mihomoparty|projectclash|clashmi|clashbox|karing)(?:[\\/\\s]|$)/i.test(agent);
            if (target) e.query.target = target;
            else if (fullMihomo || queryVariant || /^(?:mihomo|clash\\.meta)(?:[\\/\\s]|$)/i.test(agent)) e.query.target = "ClashMeta";
            // Metadata is set only after the native share token has been validated.
            // FlClash's fallback label uses filename literally: no extension on full profiles.
            const isFullProfile = (fullMihomo || queryVariant) && !target;
            const actualFormat = e.query.target || c5(e.headers) || "JSON";
            const formatSuffix = ["ClashMeta","Clash","Stash"].includes(actualFormat) ? ".yaml"
                : ["JSON","sing-box"].includes(actualFormat) ? ".json"
                : ["Surge","Loon","QX"].includes(actualFormat) ? ".conf" : ".txt";
            const filename = isFullProfile || name.toLowerCase().endsWith(formatSuffix) ? name : name + formatSuffix;
            const asciiName = /^[A-Za-z0-9._-]+$/.test(filename);
            const encodedFilename = encodeURIComponent(filename).replace(/[!'()*]/g, ch =>
                "%" + ch.charCodeAt(0).toString(16).toUpperCase());
            // RFC 6266 extended parameter preserves Unicode/custom punctuation; ASCII fallback remains safe.
            const disposition = 'inline; filename="' + (asciiName ? filename : encodedFilename) + '"' +
                (asciiName ? "" : "; filename*=UTF-8''" + encodedFilename);
            const title = /^[\\x20-\\x7e]+$/.test(name) && name === name.trim() ? name
                : "base64:" + Buffer.from(name,"utf8").toString("base64");
            const sendWithMetadata = t.send.bind(t);
            t.send = body => {
                if (!t.headersSent && t.statusCode === 200) {
                    // setHeader replaces upstream values, including arrays / differently cased duplicates.
                    t.setHeader("Content-Disposition", disposition);
                    t.setHeader("Profile-Title", title);
                }
                return sendWithMetadata(body);
            };
            if (isFullProfile) {
                const rawHost = String(e.headers["host"] || "").replace(/:\\d+$/, "").replace(/^\\[|\\]$/g, "");
                const selfRule = rawHost && /^[A-Za-z0-9.-]+$/.test(rawHost) && !/^[0-9.]+$/.test(rawHost)
                    ? '  - "DOMAIN,' + rawHost + ',DIRECT"\\n' : "";
                const spec = ''' + share_spec_js + b''';
                ''' + render_js + b'''
                let hostDefaultVariant = "standard";
                try {
                    const fs = require("fs");
                    const path = require("path");
                    const dataBase = process.env.SUB_STORE_DATA_BASE_PATH || "/var/lib/viazen-substore";
                    const vRaw = fs.readFileSync(path.join(dataBase, "mihomo-variant.txt"), "utf8").trim().toLowerCase();
                    if (vRaw === "chain" || vRaw === "standard") hostDefaultVariant = vRaw;
                } catch {}
                const effectiveVariant = queryVariant || hostDefaultVariant;
                const send = t.send.bind(t);
                t.send = body => {
                    const text = Buffer.isBuffer(body) ? body.toString("utf8") : body;
                    if (t.statusCode === 200 && typeof text === "string" && /^proxies:\\s*(?:\\r?\\n\\s*-|\\[\\])/.test(text)) {
                        const rawProxies = parseClashMetaProxies(text);
                        const origNames = rawProxies.map(p => String((p && p.name) || "").trim()).filter(Boolean);
                        if (effectiveVariant === "chain") {
                            const cloned = cloneChainProxies(rawProxies, spec);
                            const proxiesBlock = formatClashMetaProxiesYaml(cloned);
                            const suffix = spec.headChain + renderViazenMihomoGroups(origNames, false, spec, "chain") + spec.tail.replace("  # __VIAZEN_SELF_HOST__\\n", selfRule);
                            if (!t.headersSent) t.setHeader("Content-Type", "application/yaml; charset=utf-8");
                            return send(proxiesBlock + suffix);
                        }
                        const suffix = spec.headStandard + renderViazenMihomoGroups(origNames, false, spec, "standard") + spec.tail.replace("  # __VIAZEN_SELF_HOST__\\n", selfRule);
                        if (!t.headersSent) t.setHeader("Content-Type", "application/yaml; charset=utf-8");
                        return send(text.trimEnd() + "\\n" + suffix);
                    }
                    return send(body);
                };
            }
        }
        return r();
    }
    '''
    if hashlib.sha256(bundle).hexdigest()==SUB_ASSETS[0][1] and bundle.count(start)==1:
        before,_,rest=bundle.partition(start)
        original,marker,after=rest.partition(end)
        v2ray_output=b'mt.encode(t.join('+bytes([96,10,96])+b'))'
        if marker and bundle.count(v2ray_output)==1:
            patched=before+replacement+start+original+marker+after
            return patched.replace(v2ray_output,v2ray_output.replace(b't.join',b't.filter(Boolean).join'))
    raise Stop("官方 Sub-Store 固定包不匹配，无法安全应用分享路由修复。")


def substore_unit(name,text):
    atomic(UNITS/name,text,0o644)


def substore_health(sub):
    for attempt in range(5):
        pid=output(["systemctl","show","viazen-substore.service","-p","MainPID","--value"])
        sockets=listeners().get(("tcp",sub["port"]),[])
        if sockets and any(addr!=f"127.0.0.1:{sub['port']}" for addr,_ in sockets):
            raise Stop("Sub-Store 原始管理端口存在非回环监听，HTTPS 后台未开启。")
        if pid.isdecimal() and int(pid)>1 and sockets and all(
                re.search(rf"\bpid={pid}(?:,|\))",owner) for _,owner in sockets):
            try:
                if isinstance(SubStore(sub).call("/api/subs",timeout=2),list):
                    return
            except Stop:
                pass
        if attempt<4:
            time.sleep(.5)
    raise Stop("Sub-Store 的 MainPID、回环监听或官方 API 尚未就绪。可查看 systemctl status 与 journalctl -u viazen-substore.service。")


def substore_install(*,planned_port=None):
    import io
    import zipfile
    if SUBSTATE.exists() or SUBROOT.exists() or SUBDATA.exists():
        raise Stop("发现既有 Sub-Store 配置，请使用连接或维护。")
    node=shutil.which("node")
    existing_node=node
    if node and not re.match(r"v(?:22|24)\.",output([node,"--version"])):
        node=None
    local_port=planned_port if planned_port is not None else port(ask("Sub-Store 回环端口",3301))
    if local_port in used_ports():
        raise Stop("回环端口已占用。")
    if planned_port is None and not confirm("安装固定版官方 Sub-Store，管理界面仅经 SSH 回环使用"):
        return
    distro_node=not existing_node and re.match(r"(?:\d+:)?(?:22|24)\.",apt_candidate("nodejs"))
    private_node=not node and not distro_node
    if private_node and planned_port is None and not confirm("为聚合服务单独安装固定 Node.js 24.22.3，不更换系统 Node"):
        return
    packages=(["nodejs"] if distro_node else [])+([] if shutil.which("nft") else ["nftables"])
    if packages:
        if planned_port is None and not confirm("从当前发行版的软件源安装缺少的 "+ "、".join(packages)):
            return
        operation(["apt-get","update"],live=True,timeout=300)
        if "nodejs" in packages and not re.match(r"(?:\d+:)?(?:22|24)\.",apt_candidate("nodejs")):
            raise Stop("当前软件源没有受支持的 Node.js 22/24，请先准备可信运行时。")
        operation(["apt-get","install","-y","--no-install-recommends",*packages],live=True,timeout=300)
        node=shutil.which("node")
        if (not private_node and (not node or not re.match(r"v(?:22|24)\.",output([node,"--version"])))) or not shutil.which("nft"):
            raise Stop("可选组件依赖未通过实际能力复查。")
    print_step_progress("Sub-Store 核心安装",1,4,"端口与依赖已核对，开始获取官方发布包")
    bundle,frontend=[checked_asset(url,h,32*1024**2) for url,h in SUB_ASSETS]
    print_step_progress("Sub-Store 核心安装",2,4,"官方发布包已校验，开始解包")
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
    atomic(SUBROOT/"sub-store.upstream.js",bundle,0o644)
    atomic(SUBROOT/"sub-store.bundle.js",substore_share_bundle(bundle),0o644)
    for path,data in unboxed:
        full=SUBROOT/"web"/path
        atomic(full,data,0o644)
        parent=full.parent
        while parent!=SUBROOT:
            parent.chmod(0o755)
            parent=parent.parent
    prefix="admin-"+secrets.token_hex(20)
    uid=account.pw_uid
    rules=BASE/"substore.nft"
    atomic(rules,make_substore_guard(uid))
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
    print_step_progress("Sub-Store 核心安装",3,4,"运行时、前端和服务文件已就绪，开始验证回环接口")
    operation(["systemctl","daemon-reload"])
    operation(["systemctl","enable","--now","viazen-substore-guard.service","viazen-substore.service"])
    try:
        SubStore(state).wait_until_ready()
    except Stop:
        operation(["systemctl","disable","--now","viazen-substore.service"],check=False)
        raise
    atomic(SUBSTATE,json.dumps(state))
    print_step_progress("Sub-Store 核心安装",4,4,"回环接口已核验并登记")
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
        if kind=="2":
            source.update(ua="ViaZen/1.1.1",noCache=True,
                          process=[{"type":"Script Operator","args":{"mode":"script","content":SUB_NATIVE_NAIVE}}])
    created=api.call("/api/subs","POST",source)
    if created.get("name")!=name or not any(row["name"]==name for row in api.call("/api/subs")):
        raise Stop("新增来源未通过回读。")
    if kind=="2" and SUBSTATE.is_file():
        cur_sub=json.loads(SUBSTATE.read_text())
        managed=list(dict.fromkeys([*(cur_sub.get("managed_vps_sources") or []),name]))
        cur_sub["managed_vps_sources"]=managed
        atomic(SUBSTATE,json.dumps(cur_sub))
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
    save_sub_collection(api,name,names,existing=existing)
    print("集合",name,"已保存。新集合仅合并连接配置完全一致的节点，保留同 IP 或同名的不同配置。")


def save_sub_collection(api,name,names,*,existing=False):
    path="/api/collection/"+name
    body={"name":name,"subscriptions":names}
    if existing:
        api.call(path,"PATCH",body)
    else:
        body["ignoreFailedRemoteSub"]="fallbackQuiet"
        body["process"]=[{"type":"Script Operator","args":{"mode":"script","content":SUB_EXACT_DUPLICATES}},
                         {"type":"Handle Duplicate Operator","args":{"action":"rename","field":["name"]}}]
        api.call("/api/collections","POST",body)
    actual=api.call(path)
    if actual.get("subscriptions")!=names or not existing and actual.get("ignoreFailedRemoteSub")!=body["ignoreFailedRemoteSub"]:
        raise Stop("集合未通过实际回读。")


def aggregate_provider_rows(data):
    lines=data.decode("utf-8").strip().splitlines()
    if not lines or lines[0]!="proxies:" or any(not row.startswith("  - ") for row in lines[1:]):
        raise ValueError("invalid fixed exporter provider")
    return [json.loads(row[4:]) for row in lines[1:]]


def aggregate_format_keys(data,target):
    def key(name,kind,address,p):
        return name,URI_TYPES.get(kind,kind),*node_endpoint(address,p)

    if target in ("ClashMeta","Stash") or target=="Shadowrocket" and data.startswith(b"proxies:"):
        return [key(n["name"],n["type"],n["server"],n["port"]) for n in aggregate_provider_rows(data)]
    if target=="sing-box":
        return [key(n["tag"],n["type"],n["server"],n["server_port"])
                for n in json.loads(data)["outbounds"] if n.get("server")]
    if not data.strip():
        return []
    rows=[]
    for uri in subscription_lines(data,allow_empty_lines=target=="V2Ray"):
        identity=parse_node_uri(uri)
        parsed=urllib.parse.urlsplit(uri)
        title=urllib.parse.unquote(parsed.fragment)
        if parsed.scheme=="vmess":
            encoded=uri[8:].split("#",1)[0].split("?",1)[0]
            title=json.loads(decode_node_base64(encoded.encode("ascii"))).get("ps",title)
        rows.append(key(title,*identity[:3]) if identity else None)
    return rows


def inspect_aggregate_formats(api,name):
    source_ids=api.call("/api/collection/"+name)["subscriptions"]
    options="?noCache=true&noFlow=true"
    available=0
    for source in source_ids:
        try:
            rows=json.loads(api.call(f"/download/{urllib.parse.quote(source,safe='')}/JSON"+options,raw=True))
            if not isinstance(rows,list) or not rows:
                raise ValueError
        except (Stop,OSError,ValueError):
            print("来源",source,"刷新失败或无有效节点；请核对该来源地址及认证。")
        else:
            available+=len(rows)
            print("来源",source,"预处理后",len(rows),"项。")
    path=f"/download/collection/{name}/"
    nodes=json.loads(api.call(path+"JSON"+options,raw=True))
    if not isinstance(nodes,list) or not nodes:
        raise Stop("集合未返回有效节点列表。")
    expected=[(row["name"],URI_TYPES.get(row["type"],row["type"]),*node_endpoint(row["server"],row["port"]))
              for row in nodes]
    delta=available-len(expected)
    print(f"官方集合刷新成功，共 {len(expected)} 项。来源 {len(source_ids)} 个；来源预处理后 {available} 项。")
    if delta>=0:
        print("集合去重或过滤差额",delta,"项；以当前集合处理规则为准。")
    for target in ("URI","V2Ray","ClashMeta","sing-box","Shadowrocket","Stash"):
        try:
            actual=aggregate_format_keys(api.call(path+target+options,raw=True),target)
        except (Stop,OSError,ValueError,KeyError,AttributeError,TypeError):
            print(target,f"未核对 {len(expected)} 个集合节点。转换失败、格式不支持或正文不符合预期。")
            continue
        remaining=Counter(actual)
        missing=[]
        for number,key in enumerate(expected,1):
            if remaining[key]:
                remaining[key]-=1
            else:
                missing.append((number,key[1]))
        print(target,"输出",len(actual),"条，已匹配",len(expected)-len(missing),"项，差额",len(missing),"项。")
        for number,kind in missing:
            reason="此 URI 导出格式不支持 Naive；可用 sing-box" if kind=="naive" and target in ("URI","V2Ray") else "上游格式未返回对应节点，请核对协议和转换选项"
            print(f"  集合第 {number} 项 ({kind})：{reason}。")


AGGREGATE_PROFILES=Path("/etc/viazen-aggregate-profiles")
SINGBOX_ROUTER_FILE="viazen-singbox-router"
MIHOMO_ROUTER_FILE="viazen-mihomo-router"

ROUTING_RULE_SETS=(
    ("private","domain","geosite/private.mrs","geosite/private.srs"),
    ("cn","domain","geosite/cn.mrs","geosite/cn.srs"),
    ("cn-ip","ipcidr","geoip/cn.mrs","geoip/cn.srs"),
    ("openai","domain","geosite/openai.mrs","geosite/openai.srs"),
    ("anthropic","domain","geosite/anthropic.mrs","geosite/anthropic.srs"),
    ("google-gemini","domain","geosite/google-gemini.mrs","geosite/google-gemini.srs"),
    ("perplexity","domain","geosite/perplexity.mrs","geosite/perplexity.srs"),
    ("tiktok","domain","geosite/tiktok.mrs","geosite/tiktok.srs"),
    ("instagram","domain","geosite/instagram.mrs","geosite/instagram.srs"),
    ("facebook","domain","geosite/facebook.mrs","geosite/facebook.srs"),
    ("whatsapp","domain","geosite/whatsapp.mrs","geosite/whatsapp.srs"),
    ("line","domain","geosite/line.mrs","geosite/line.srs"),
    ("twitter","domain","geosite/twitter.mrs","geosite/twitter.srs"),
    ("youtube","domain","geosite/youtube.mrs","geosite/youtube.srs"),
    ("netflix","domain","geosite/netflix.mrs","geosite/netflix.srs"),
    ("disney","domain","geosite/disney.mrs","geosite/disney.srs"),
    ("telegram","domain","geosite/telegram.mrs","geosite/telegram.srs"),
    ("telegram-ip","ipcidr","geoip/telegram.mrs","geoip/telegram.srs"),
    ("github","domain","geosite/github.mrs","geosite/github.srs"),
    ("google","domain","geosite/google.mrs","geosite/google.srs"),
    ("microsoft","domain","geosite/microsoft.mrs","geosite/microsoft.srs"),
    ("apple","domain","geosite/apple.mrs","geosite/apple.srs"),
    ("steam","domain","geosite/steam.mrs","geosite/steam.srs"),
)
ROUTING_STEAM_DL_DOMAINS=(
    "steamcontent.com","dl.steam.clngaa.com","dl.steam.ksyna.com",
    "st.dl.bscstorage.net","st.dl.eccdnx.com","st.dl.pinyuncloud.com",
)
ROUTING_AI_GROUPS=(
    ("OpenAI",("openai.com","chatgpt.com","oaistatic.com","oaiusercontent.com","sora.com","chat.com"),"openai"),
    ("Claude",("claude.ai","anthropic.com","claudeusercontent.com","claude.com","clau.de"),"anthropic"),
    ("Gemini",("gemini.google.com","aistudio.google.com","bard.google.com","generativelanguage.googleapis.com",
               "aicode.googleapis.com","cloudcode-pa.googleapis.com","cloudaicompanion.googleapis.com",
               "antigravity.google","antigravity-unleash.goog","antigravity.googleapis.com","antigravity-pa.googleapis.com",
               "ai.google.dev","makersuite.google.com","notebooklm.google.com","notebooklm.google"),"google-gemini"),
    ("Copilot",("copilot.microsoft.com","copilot.cloud.microsoft","githubcopilot.com","copilot.com","github.ai",
                "copilot-workspace.githubnext.com","copilot-proxy.githubusercontent.com",
                "copilot-telemetry.githubusercontent.com","sydney.bing.com","edgeservices.bing.com","bingapis.com"),None),
    ("Perplexity",("perplexity.ai","pplx.ai","perplexity.com"),"perplexity"),
)
ROUTING_TIKTOK_DOMAINS=(
    "tiktok.com","tiktokcdn.com","tiktokv.com","tiktokcdn-us.com","tiktokcdn-eu.com","tiktokw.us",
    "ttwstatic.com","musical.ly","byteoversea.com","ibytedtos.com","ibyteimg.com","muscdn.com","tik-tokapi.com",
)
ROUTING_SOCIAL_GROUPS=(
    ("Instagram",("instagram.com","cdninstagram.com","ig.me"),"instagram"),
    ("Facebook",("facebook.com","fbcdn.net","fb.com","messenger.com","threads.net","threads.com"),"facebook"),
    ("WhatsApp",("whatsapp.com","whatsapp.net","wa.me"),"whatsapp"),
    ("LINE",("line.me","line-scdn.net","line-apps.com"),"line"),
)
ROUTING_X_DOMAINS=("x.com","twitter.com","twimg.com","t.co")
# >>> VIAZEN_MIHOMO_RULES_BEGIN
EMBEDDED_MIHOMO_RULES_VERSION = "V1.1.0-RC4.2"
EMBEDDED_MIHOMO_RULES_SHA256 = "8f4fd2538bcc623f5e912280d6ccd8d2420298ca8df128447bfd55ca9fd14582"
ROUTING_RULE_SETS = (
    ("private", "domain", "geosite/private.mrs"),
    ("cn", "domain", "geosite/cn.mrs"),
    ("cn-ip", "ipcidr", "geoip/cn.mrs"),
    ("openai", "domain", "geosite/openai.mrs"),
    ("anthropic", "domain", "geosite/anthropic.mrs"),
    ("google-gemini", "domain", "geosite/google-gemini.mrs"),
    ("perplexity", "domain", "geosite/perplexity.mrs"),
    ("tiktok", "domain", "geosite/tiktok.mrs"),
    ("instagram", "domain", "geosite/instagram.mrs"),
    ("facebook", "domain", "geosite/facebook.mrs"),
    ("whatsapp", "domain", "geosite/whatsapp.mrs"),
    ("line", "domain", "geosite/line.mrs"),
    ("twitter", "domain", "geosite/twitter.mrs"),
    ("youtube", "domain", "geosite/youtube.mrs"),
    ("netflix", "domain", "geosite/netflix.mrs"),
    ("netflix-ip", "ipcidr", "geoip/netflix.mrs"),
    ("disney", "domain", "geosite/disney.mrs"),
    ("telegram", "domain", "geosite/telegram.mrs"),
    ("telegram-ip", "ipcidr", "geoip/telegram.mrs"),
    ("github", "domain", "geosite/github.mrs"),
    ("googlefcm", "domain", "geosite/googlefcm.mrs"),
    ("google", "domain", "geosite/google.mrs"),
    ("google-ip", "ipcidr", "geoip/google.mrs"),
    ("onedrive", "domain", "geosite/onedrive.mrs"),
    ("microsoft", "domain", "geosite/microsoft.mrs"),
    ("apple", "domain", "geosite/apple.mrs"),
    ("steam", "domain", "geosite/steam.mrs"),
)

# ---------------------------------------------------------------------------
# 2. Local Domain Fallbacks (survive MRS fetch failure / cold start)
# ---------------------------------------------------------------------------
ROUTING_STEAM_DL_DOMAINS = (
    "steamcontent.com", "dl.steam.clngaa.com", "dl.steam.ksyna.com",
    "st.dl.bscstorage.net", "st.dl.eccdnx.com", "st.dl.pinyuncloud.com",
)

ROUTING_AI_GROUPS = (
    ("OpenAI", ("openai.com", "chatgpt.com", "oaistatic.com", "oaiusercontent.com", "sora.com", "chat.com"), "openai"),
    ("Claude", ("claude.ai", "anthropic.com", "claudeusercontent.com", "claude.com", "clau.de"), "anthropic"),
    ("Gemini", (
        "gemini.google.com", "gemini.gstatic.com", "aistudio.google.com", "bard.google.com",
        "generativelanguage.googleapis.com", "aiplatform.googleapis.com", "aicode.googleapis.com",
        "cloudcode-pa.googleapis.com", "daily-cloudcode-pa.googleapis.com", "cloudaicompanion.googleapis.com",
        "antigravity.google", "antigravity-unleash.goog", "antigravity.googleapis.com", "antigravity-pa.googleapis.com",
        "ai.google.dev", "makersuite.google.com",
        "notebooklm.google.com", "notebooklm.google", "notebooklm.googleapis.com",
    ), "google-gemini"),
    ("Copilot", (
        "copilot.microsoft.com", "copilot.cloud.microsoft", "githubcopilot.com", "copilot.com", "github.ai",
        "copilot-workspace.githubnext.com", "copilot-proxy.githubusercontent.com",
        "copilot-telemetry.githubusercontent.com", "sydney.bing.com", "edgeservices.bing.com", "bingapis.com",
    ), None),
    ("Perplexity", ("perplexity.ai", "pplx.ai", "perplexity.com"), "perplexity"),
)

ROUTING_TIKTOK_DOMAINS = (
    "tiktok.com", "tiktokcdn.com", "tiktokv.com", "tiktokcdn-us.com", "tiktokcdn-eu.com", "tiktokw.us",
    "ttwstatic.com", "musical.ly", "byteoversea.com", "ibytedtos.com", "ibyteimg.com", "muscdn.com", "tik-tokapi.com",
)

ROUTING_SOCIAL_GROUPS = (
    ("Instagram", ("instagram.com", "cdninstagram.com", "ig.me"), "instagram"),
    ("Facebook", ("facebook.com", "fbcdn.net", "fb.com", "messenger.com", "threads.net", "threads.com"), "facebook"),
    ("WhatsApp", ("whatsapp.com", "whatsapp.net", "wa.me"), "whatsapp"),
    ("LINE", ("line.me", "line-scdn.net", "line-apps.com"), "line"),
)

ROUTING_X_DOMAINS = ("x.com", "twitter.com", "twimg.com", "t.co")

ROUTING_YOUTUBE_FALLBACK_DOMAINS = (
    "youtube.com", "youtu.be", "ytimg.com", "googlevideo.com",
)

ROUTING_GOOGLE_FCM_DOMAINS = (
    "mtalk.google.com", "mtalk4.google.com", "mtalk-dev.google.com", "mtalk-staging.google.com",
    "alt1-mtalk.google.com", "alt2-mtalk.google.com", "alt3-mtalk.google.com", "alt4-mtalk.google.com",
    "alt5-mtalk.google.com", "alt6-mtalk.google.com", "alt7-mtalk.google.com", "alt8-mtalk.google.com",
)

ROUTING_GOOGLE_AUTH_QUIC_DOMAINS = (
    "accounts.google.com", "accounts.google.cn", "myaccount.google.com",
    "oauth2.googleapis.com", "openidconnect.googleapis.com", "accounts.googleusercontent.com",
)

ROUTING_GOOGLE_FALLBACK_DOMAINS = (
    "accounts.google.com", "accounts.google.cn", "myaccount.google.com",
    "oauth2.googleapis.com", "accounts.googleusercontent.com",
    "gstatic.com", "googleusercontent.com", "googleapis.com", "googleapis.cn",
    "google.com", "google.cn", "google.com.hk", "recaptcha.net",
)

ROUTING_ONEDRIVE_DOMAINS = (
    "1drv.com", "1drv.ms", "livefilestore.com",
    "onedrive.com", "onedrive.live.com", "storage.live.com",
)

ROUTING_CN_FALLBACK_DOMAINS = (
    "cn",
    "baidu.com", "bdstatic.com", "qq.com", "weixin.qq.com", "wechat.com",
    "taobao.com", "tmall.com", "alicdn.com", "alipay.com", "aliyun.com",
    "jd.com", "bilibili.com", "hdslb.com", "douyin.com", "bytedance.com", "byteimg.com",
    "zhihu.com", "weibo.com", "163.com", "126.com", "meituan.com", "dianping.com",
    "ctrip.com", "xiaohongshu.com", "pinduoduo.com", "mi.com", "xiaomi.com",
    "huawei.com", "douban.com", "csdn.net",
)

# ---------------------------------------------------------------------------
# 3. Unified Airport Announcement Filter (V1.0.0-RC1 + whole-name anchored extensions)
# ---------------------------------------------------------------------------
_INFO_LEAD = r"^(?:[\[\(【][^\]\)】]*[\]\)】]\s*)*[\s⏰🚫📢⚠️🔔💬🌐📍👉🔴❗⭐🔥💡📌✨\-\|_·•]*"

ROUTING_INFO_EXCLUDE = (
    r"(?i)("
    r"剩余流量|剩餘流量|已用流量|流量已用|总流量|總流量|流量剩余|流量剩餘|流量重置|流量用尽|流量用盡|可用流量|流量不足"
    r"|(?:套餐|订阅|訂閱|会员|會員|账号|帳號|服务|服務|VIP)?(?:到期|过期|過期)(?:时间|時間|日期|日)?(?:[\s:：\-]|$)|有效期至|已到期|已过期|已過期"
    r"|距离(?:下次)?重置|距離(?:下次)?重置|下次重置|重置日期|重置时间|重置時間|重置剩余|重置剩餘"
    r"|更新订阅|更新訂閱|重新订阅|重新訂閱|订阅失效|訂閱失效|订阅地址|訂閱地址|导入订阅|導入訂閱|刷新订阅|刷新訂閱"
    r"|请勿使用|請勿使用|请勿连接|請勿連接|节点维护|節點維護|维护中|維護中|服务暂停|服務暫停|暂停服务|暫停服務|禁止使用|无法使用|無法使用"
    r"|(?:^|[\s\[\(【\]\)】\|·\-_])(?:(?:最新|永久|备用|備用)?(?:官网|官網|官方)(?:地址|网址|網址|网站|網站|域名|频道|頻道|客服|群组|群組)?|网址|網址|网站|網站|客服群|交流群|通知群|电报群|電報群|公告|最新域名|发布页|發布頁|防失联|防失聯|失联|失聯)(?:[\s:：\]\)】\|·\-_]|$)"
    r"|(?:^|[\s\[\(【\]\)】\|·\-_])(?:剩余|剩餘|已用|流量|到期|过期|過期|重置|客服|群组|群組|频道|頻道|域名|通知)\s*[:：]"
    r"|\d+(?:\.\d+)?\s*(?:[KMGT]i?B)\s*/\s*\d+(?:\.\d+)?\s*(?:[KMGT]i?B)"
    r"|Traffic\s*(?:Left|Remaining|Used|Reset)|(?:Remaining|Used|Total)\s*Traffic|Data\s*(?:Left|Remaining|Used)"
    r"|Expire(?:d|\s*Date|\s*Time)?\s*[:：\-\d]|Expiration|Reset\s*(?:Time|Date|Day|In)"
    r"|Official\s*(?:Site|Website|Channel|Group|Support)|Subscription\s*(?:Expired|Invalid|Update)"
    r"|Do\s*Not\s*Use|Service\s*Suspended|(?:^|[\s\[\(【\]\)】\|·\-_])(?:Notice|Announcement|Maintenance)(?:[\s:：\]\)】\|·\-_]|$)"
    + rf"|{_INFO_LEAD}(?:最后|最新|最後)?更新(?:于|於|时间|時間|日期)?\s*[:：]?\s*\d{{4}}[-/.年]\d\d?[-/.月]\d\d?日?"
    + rf"|{_INFO_LEAD}(?:官|官网|官網|备|備|备用|備用|主站|备站|備站|发布|發布)\s*[:：]\s*(?:https?://)?(?:[\u4e00-\u9fffA-Za-z0-9-]+\.)+[A-Za-z][A-Za-z]+(?:[/\?#]\S*)?"
    + rf"|{_INFO_LEAD}(?:日更\s*\d+\s*[号號日]\s*大更(?:新)?|每日更新|每[月周週]\s*\d*\s*[号號日]?\s*(?:大更新|定期更新|更新(?:节点|節點)))"
    + rf"|{_INFO_LEAD}(?:分享滥用封禁|分享濫用封禁|禁止分享|禁止共享(?:账号|帳號|订阅|訂閱)?|严禁分享(?:订阅|訂閱)?|嚴禁分享(?:订阅|訂閱)?|禁止公开订阅|禁止公開訂閱|滥用封号|濫用封號|违规使用封禁|違規使用封禁|分享即封禁)"
    + r")"
)

# ---------------------------------------------------------------------------
# 4. Region Definitions & Chain Isolation Constants
# ---------------------------------------------------------------------------
ROUTING_REGIONS = (
    ("🇺🇸 美国", r"(?i)(🇺🇸|美国|美國|洛杉矶|洛杉磯|凤凰城|鳳凰城|纽约|紐約|圣何塞|聖何塞|硅谷|矽谷|西雅图|西雅圖|芝加哥|达拉斯|達拉斯|United[ -]?States|America|Los[ -]?Angeles|San[ -]?Jose|Seattle|(?:^|[^A-Za-z])(?:(?:US|USA|LAX|SJC|NYC)\d*|SEA[\s\-_]?\d+)(?:[^A-Za-z0-9]|$))", True),
    ("🇯🇵 日本", r"(?i)(🇯🇵|日本|东京|東京|大阪|埼玉|名古屋|Japan|Tokyo|Osaka|(?:^|[^A-Za-z])(?:JP|JPN|NRT|HND|KIX|TYO)\d*(?:[^A-Za-z0-9]|$))", True),
    ("🇸🇬 新加坡", r"(?i)(🇸🇬|新加坡|狮城|獅城|Singapore|(?:^|[^A-Za-z])(?:(?:SG|SGP)\d*|SIN[\s\-_]?\d+)(?:[^A-Za-z0-9]|$))", True),
    ("🇹🇼 台湾", r"(?i)(🇹🇼|台湾|台灣|台北|臺北|台中|臺中|高雄|新北|彰化|Taiwan|Taipei|(?:^|[^A-Za-z])(?:TW|TWN|TPE|KHH)\d*(?:[^A-Za-z0-9]|$))", True),
    ("🇬🇧 英国", r"(?i)(🇬🇧|英国|英國|伦敦|倫敦|United[ -]?Kingdom|Britain|London|(?:^|[^A-Za-z])(?:UK|GBR|LHR|LON)\d*(?:[^A-Za-z0-9]|$)|(?:^|[^A-Za-z0-9])GB[\s\-_]?\d+(?:[^A-Za-z0-9]|$)|(?:^|[^0-9A-Za-z\s]\s*|[^A-Za-z0-9\s])GB(?:[^A-Za-z0-9/]|$))", True),
    ("🇲🇾 马来西亚", r"(?i)(🇲🇾|马来西亚|馬來西亞|马来|馬來|吉隆坡|Malaysia|Kuala[ -]?Lumpur|(?:^|[^A-Za-z])(?:MY|MYS|KUL)\d*(?:[^A-Za-z0-9]|$))", True),
    ("🇩🇪 德国", r"(?i)(🇩🇪|德国|德國|法兰克福|法蘭克福|柏林|慕尼黑|Germany|Frankfurt|Berlin|Munich|(?:^|[^A-Za-z])(?:DE|DEU|FRA|MUC)\d*(?:[^A-Za-z0-9]|$))", True),
    ("🇰🇷 韩国", r"(?i)(🇰🇷|韩国|韓國|首尔|首爾|春川|Korea|Seoul|(?:^|[^A-Za-z])(?:KR|KOR|ICN|SEL)\d*(?:[^A-Za-z0-9]|$))", True),
    ("🇭🇰 香港", r"(?i)(🇭🇰|香港|Hong[ -]?Kong|(?:^|[^A-Za-z])(?:HK|HKG)\d*(?:[^A-Za-z0-9]|$))", True),
)

CHAIN_CHANNELS = (
    ("shared", "🔗 共享前置", "🏠 共享出口", "【共享】", "_chain_shared"),
    ("a", "🔗 独立前置 A", "🏠 独立出口 A", "【独立A】", "_chain_a"),
    ("b", "🔗 独立前置 B", "🏠 独立出口 B", "【独立B】", "_chain_b"),
)

CHAIN_COPY_ANY_RE = r"^【(?:共享|独立[AB])】"
CHAIN_COPY_SHARED_RE = r"^【共享】"
CHAIN_COPY_A_RE = r"^【独立A】"
CHAIN_COPY_B_RE = r"^【独立B】"
CHAIN_COPY_AB_RE = r"^【独立[AB]】"


def _region_pattern_variants(pattern):
    core = pattern[4:] if pattern.startswith("(?i)") else pattern
    no_lead = (
        core.replace("(?:^|[^A-Za-z])", "")
        .replace("(?:^|[^A-Za-z0-9])", "")
        .replace(r"(?:^|[^0-9A-Za-z\s]\s*|[^A-Za-z0-9\s])", "")
    )
    no_trail = core.replace("(?:[^A-Za-z0-9]|$)", "").replace("(?:[^A-Za-z0-9/]|$)", "")
    bare = no_lead.replace("(?:[^A-Za-z0-9]|$)", "").replace("(?:[^A-Za-z0-9/]|$)", "")
    return core, no_lead, no_trail, bare


def _combine_exclude(prefix_re, base_re):
    """Prepend a chain-copy exclusion regex onto a base (?i)... exclude regex."""
    if not prefix_re:
        return base_re
    if not base_re:
        return prefix_re
    if base_re.startswith("(?i)(?:") and base_re.endswith(")"):
        return f"(?i)(?:{prefix_re}|" + base_re[7:]
    if base_re.startswith("(?i)(") and base_re.endswith(")"):
        return f"(?i)({prefix_re}|" + base_re[5:]
    return f"(?:{prefix_re}|{base_re})"


@functools.lru_cache(maxsize=None)
def routing_region_exclude_pattern(region_name):
    """Build compact RE2/JS/Python-safe exclude regex for a single preset region."""
    target = next((pat for name, pat, _ in ROUTING_REGIONS if name == region_name), None)
    if not target:
        return None
    others = [pat for name, pat, _ in ROUTING_REGIONS if name != region_name]
    if not others:
        return None
    info_core = ROUTING_INFO_EXCLUDE[4:] if ROUTING_INFO_EXCLUDE.startswith("(?i)") else ROUTING_INFO_EXCLUDE
    r_core, r_no_lead, r_no_trail, r_bare = _region_pattern_variants(target)
    o_cores = [_region_pattern_variants(p)[0] for p in others]
    o_no_leads = [_region_pattern_variants(p)[1] for p in others]
    o_no_trails = [_region_pattern_variants(p)[2] for p in others]
    o_bares = [_region_pattern_variants(p)[3] for p in others]
    o_core = "|".join(o_cores)
    o_no_lead = "|".join(o_no_leads)
    o_no_trail = "|".join(o_no_trails)
    o_bare = "|".join(o_bares)
    arrow = r"(?:→|->|=>|»|›|＞|>)"
    marker_pre_strict = r"(?:via[\s:\-_/\(\[【]+|relay[\s:\-_/\(\[【]+|(?:经|經|借道|通过|通過)[\s:\-_/\(\[【]*)"
    marker_pre_dual = r"(?:(?:前置|中转|中轉|跳板|入口)[\s:：/\(\[【]*)"
    marker_pre_start = r"(?:via[\s:\-_/\(\[【]+|relay[\s:\-_/\(\[【]+|(?:经|經|前置|中转|中轉|跳板|入口|借道|通过|通過)[\s:\-_/\(\[【]*)"
    marker_post_tight = r"(?:(?:前置|中转|中轉|跳板|入口|转|轉)(?:.*[^A-Za-z])?|relay(?:[^A-Za-z].*[^A-Za-z]|[^A-Za-z]))"
    marker_post_spaced = r"(?:[\s\-_]{1,3}(?:前置|中转|中轉|跳板|入口|转|轉|relay)[\s\-_/]+(?:.*[^A-Za-z])?)"
    marker_post_end = r"(?:前置|中转|中轉|跳板|入口|转|轉|relay(?:[^A-Za-z]|$))"
    exit_post = r"(?:落地|出口|exit(?:[^A-Za-z]|$))"
    brand_post = r"(?:机场|機場|梯子|订阅|訂閱|网络|網路|科技|云|雲|airport|cloud|vpn|sub)"
    unlock_tag = r"(?:解锁|解鎖|unlock|netflix|nf(?:[^A-Za-z]|$)|disney\+?|tiktok|chatgpt|openai|gpt|hulu|hbo|abema|dmm|bbc|巴哈|动画疯|動畫瘋|流媒体|流媒體)"
    unk_exit_after = r"(?:[\u4e00-\u9fff]{2,}|[A-Za-z]{2}\d{2}(?:[^A-Za-z0-9]|$))"
    unk_exit_before = r"(?:^(?:[\[\(【][^\]\)】]*[\]\)】]\s*)*(?:[\u4e00-\u9fff]{2,}|[A-Za-z]{2,}\d*)(?:[\s\-_/\(\[【:：]+))"
    plain_tail = r"(?:[\s\-_/\|·]*(?:\d+|REALITY|VISION|HY2|ANYTLS|NAIVE|VLESS|VMESS|TROJAN|TUIC|TLS|WS|GRPC|SS2022|SS|IPLC|IEPL|BGP|专线|專線|原生|家宽|家寬|住宅|低倍率|高倍率|\d+(?:\.\d+)?(?:倍率|x)|无限流量|無限流量|游戏专线|遊戲專線|\d+(?:\.\d+)?\s*(?:GB|TB|Gbps|Mbps)))*$"

    front_before_other = (
        f"{marker_pre_start}(?:{r_bare})[^A-Za-z0-9]+(?:.*[^A-Za-z])?"
        f"|(?:{r_no_trail})(?:{marker_post_tight}|{marker_post_spaced})"
        rf"|(?:{r_no_trail})[\s\-_]{{0,2}}{brand_post}[\s\-_/\|·\]\)】]+(?:.*[^A-Za-z])?"
        rf"|^(?:[\[\(【][^\]\)】]*[\]\)】]\s*)*[\[\(【](?:[^\]\)】]*[^A-Za-z])?(?:{r_bare})(?:[^A-Za-z0-9][^\]\)】]*)?[\]\)】]\s*(?:.*[^A-Za-z])?"
    )
    branches = (
        info_core,
        rf"(?:{r_no_trail})(?:[^A-Za-z0-9]*|[^A-Za-z0-9].*){arrow}\s*\S",
        f"{marker_pre_strict}(?:{r_no_lead})",
        rf"(?:{o_no_trail}|^(?:[\[\(【][^\]\)】]*[\]\)】]\s*)*(?:[\u4e00-\u9fff]{{2,}}|[A-Za-z]{{2,}}\d*))(?:[^A-Za-z0-9].*)?[\s\-_/\(\[【:：]{marker_pre_dual}(?:{r_no_lead})",
        rf"^(?:[\[\(【][^\]\)】]*[\]\)】]\s*)*(?:{o_no_trail})[\s\-_/\|·,&+]+(?:{r_bare}){plain_tail}",
        f"(?:{front_before_other})(?:{o_no_lead})",
        f"(?:{marker_pre_start}(?:{r_bare})[^A-Za-z0-9]+(?:.*[^A-Za-z])?|(?:{r_no_trail})(?:{marker_post_tight}|{marker_post_spaced}))(?:{unk_exit_after})",
        rf"(?:{o_core})(?:.*[^A-Za-z])?(?:(?:{r_bare})[\s\-_]{{0,3}}{marker_post_end}|{unlock_tag}[\s:\-_+/]*(?:{r_no_lead})|(?:{r_no_trail})[\s\-_区區]{{0,2}}{unlock_tag})",
        f"{unk_exit_before}(?:.*[^A-Za-z])?(?:{r_bare})[\\s\\-_]{{0,3}}{marker_post_end}",
        f"(?:{r_core})(?:.*[^A-Za-z])?(?:{o_bare}|{unk_exit_after})[\\s\\-_]{{0,3}}{exit_post}",
        rf"^(?:[\[\(【][^\]\)】]*[\]\)】]\s*)*(?:{r_no_trail})[\s\-_/\|·,&+]+(?:{o_bare}){plain_tail}",
    )
    return "(?i)(?:" + "|".join(branches) + ")"


def routing_other_exclude_pattern():
    """Build compact RE2/JS/Python-safe exclude regex for 🌍 其他地区."""
    info_core = ROUTING_INFO_EXCLUDE[4:] if ROUTING_INFO_EXCLUDE.startswith("(?i)") else ROUTING_INFO_EXCLUDE
    k_no_leads = [_region_pattern_variants(p)[1] for _, p, _ in ROUTING_REGIONS]
    k_no_trails = [_region_pattern_variants(p)[2] for _, p, _ in ROUTING_REGIONS]
    k_bares = [_region_pattern_variants(p)[3] for _, p, _ in ROUTING_REGIONS]
    k_no_lead = "|".join(k_no_leads)
    k_no_trail = "|".join(k_no_trails)
    k_bare = "|".join(k_bares)
    arrow = r"(?:→|->|=>|»|›|＞|>)"
    c = r"→>»›＞经經转轉借通前跳入落出🇺🇸🇯🇵🇸🇬🇹🇼🇬🇧🇲🇾🇩🇪🇰🇷🇭🇰"
    cjk_h = r"美日新台臺英马馬德韩韓香"
    no_rel = (
        rf"(?:[^{c}{cjk_h}v]"
        rf"|v(?:v|iv)*(?:[^{c}{cjk_h}vi]|i[^{c}{cjk_h}va])"
        rf"|美[^国國]|日[^本]|新[^加]|台[^湾灣北中]|臺[^湾灣北中]|英[^国國]|马[^来]|馬[^來]|德[^国國]|韩[^国國]|韓[^國]|香[^港])"
    )
    no_rel_tail = rf"(?:v(?:v|iv)*i?|[{cjk_h}])?"
    same_sep = r"(?:[\s\-_/\|·]|专线|專線|原生|家宽|家寬|住宅|IPLC|IEPL|BGP|高速|低倍率|高倍率)*"
    k_plain_clusters = []
    for _, p, _ in ROUTING_REGIONS:
        rp = (
            _region_pattern_variants(p)[0]
            .replace("(?:^|[^A-Za-z])", rf"(?:^|[^A-Za-z{c}])")
            .replace("(?:^|[^A-Za-z0-9])", rf"(?:^|[^A-Za-z0-9{c}])")
            .replace("(?:[^A-Za-z0-9]|$)", rf"(?:[^A-Za-z0-9{c}]|$)")
            .replace("(?:[^A-Za-z0-9/]|$)", rf"(?:[^A-Za-z0-9/{c}]|$)")
        )
        rp_nl = _region_pattern_variants(p)[1]
        k_plain_clusters.append(f"(?:{rp})(?:{same_sep}(?:{rp_nl}))*")
    k_plain = "|".join(k_plain_clusters)

    marker_post_end = r"(?:前置|中转|中轉|跳板|入口|转|轉|relay(?:[^A-Za-z]|$))"
    exit_post = r"(?:落地|出口|exit(?:[^A-Za-z]|$))"
    brand_post = r"(?:机场|機場|梯子|订阅|訂閱|网络|網路|科技|云|雲|airport|cloud|vpn|sub)"
    unlock_tag = r"(?:解锁|解鎖|unlock|netflix|nf(?:[^A-Za-z]|$)|disney\+?|tiktok|chatgpt|openai|gpt|hulu|hbo|abema|dmm|bbc|巴哈|动画疯|動畫瘋|流媒体|流媒體)"

    lead_src = r"(?:[\[\(【][^\]\)】]*[\]\)】]\s*)*"
    lead_brand = rf"(?:[^\s→>»›＞]*{brand_post}[\s\-_/\|·]+)?"
    before_k_exit = (
        rf"(?:经|經|前置|中转|中轉|跳板|入口|借道|通过|通過)[\s:\-_/\(\[【]*[^\s\]）】\-_/]+(?:[\s\]）】\-_/]+|落地)(?:.*[^A-Za-z])?"
        rf"|[^\s:\[\(【\-_][\s\-_]{{0,2}}(?:前置|中转|中轉|跳板|入口|转|轉)(?:[\s\-_/]+(?:.*[^A-Za-z])?|)?"
    )
    after_k_exit = (
        rf"(?:[^A-Za-z0-9].*)?(?:[\s\-_/\(\[【:：](?:via[\s:\-_/\(\[【]+|relay[\s:\-_/\(\[【]+|(?:经|經|借道|通过|通過)[\s:\-_/\(\[【]*|(?:前置|中转|中轉|跳板|入口)[\s:：/\(\[【]*)|(?:经|經|借道|通过|通過)[\s:\-_/\(\[【]*|[\s\-_/\(\[【]+[^\s\-_/\(\[【中转轉前置跳板入口]+[\s\-_]{{0,3}}{marker_post_end}|{unlock_tag})"
    )
    branches = (
        info_core,
        f"^{lead_src}{lead_brand}{no_rel}*(?:{k_plain}){no_rel}*{no_rel_tail}$",
        rf".*{arrow}[^→>»›＞]*(?:{k_no_lead})[^→>»›＞]*$",
        f"(?:{before_k_exit})(?:{k_no_lead})",
        f"(?:{k_no_trail}){after_k_exit}",
        f"(?:{k_bare})[\\s\\-_]{{0,3}}{exit_post}",
        rf"^{lead_src}(?:{k_no_trail})[\s\-_]{{0,3}}(?:前置|中转|中轉|跳板|入口)(?:[\s\-_]*(?:\d+|REALITY|VISION|HY2|ANYTLS|NAIVE|WS|GRPC|TLS|VLESS|TROJAN|TUIC|SS2022|SS))*$",
    )
    return "(?i)(?:" + "|".join(branches) + ")"


ROUTING_OTHER_EXCLUDE = routing_other_exclude_pattern()


def _select_active_regions(active_nodes=None):
    """Select active regions from node names, filtering announcements and chain copies."""
    if active_nodes is None:
        return list(ROUTING_REGIONS), True
    names = []
    for raw in active_nodes:
        n = str(raw).strip()
        if not n:
            continue
        if re.search(CHAIN_COPY_ANY_RE, n):
            continue
        if re.search(ROUTING_INFO_EXCLUDE, n):
            continue
        names.append(n)
    if not names:
        return [], False
    active = []
    matched = set()
    for r_name, r_pat, ai_ok in ROUTING_REGIONS:
        excl = routing_region_exclude_pattern(r_name)
        hits = [n for n in names if re.search(r_pat, n) and not (excl and re.search(excl, n))]
        if hits:
            active.append((r_name, r_pat, ai_ok))
            matched.update(hits)
    include_other = any(n not in matched for n in names)
    return active, include_other


# ---------------------------------------------------------------------------
# 6b. Canonical Outer Proxy-Group Ordering (shared by Core & Downstream)
# ---------------------------------------------------------------------------
CHAIN_GROUP_ORDER = (
    "🔗 共享前置",
    "🏠 共享出口",
    "🔗 独立前置 A",
    "🏠 独立出口 A",
    "🔗 独立前置 B",
    "🏠 独立出口 B",
)
CHAIN_GROUP_NAME_SET = frozenset(CHAIN_GROUP_ORDER)
REGION_GROUP_NAMES = frozenset({r[0] for r in ROUTING_REGIONS} | {"🌍 其他地区"})
CORE_AUX_AND_BASE_GROUP_NAMES = frozenset({"⚡ 自动测速", "🔄 故障转移", "🎯 手动选择", "国内网站", "漏网流量"})
AIRPORT_DIRECT_GROUP_PATTERN = re.compile(r"机场直选|直选节点|原机场节点")


def reorder_chain_proxy_groups(groups, *, name_getter=None):
    """Deterministically place the 6 chain groups consecutively after the last region group.

    Placement rule (without modifying any group's internal fields/proxies):
      - Extract any present chain groups in canonical CHAIN_GROUP_ORDER.
      - Preserve relative order of all non-chain groups in `others`.
      - If at least one region group exists in `others`, insert the chain zone
        immediately after the last region group.
      - If zero region groups exist, insert after ordinary + aux/base groups and
        immediately before any trailing airport-direct group (or at end if none).
    """
    seq = list(groups)
    get_name = name_getter or (lambda g: g.get("name", "") if isinstance(g, dict) else getattr(g, "name", str(g)))
    by_name = {}
    others = []
    for item in seq:
        name = get_name(item)
        if name in CHAIN_GROUP_NAME_SET:
            if name not in by_name:
                by_name[name] = item
        else:
            others.append(item)

    if not by_name:
        return seq

    chain_zone = [by_name[name] for name in CHAIN_GROUP_ORDER if name in by_name]
    last_region_idx = max(
        (i for i, item in enumerate(others) if get_name(item) in REGION_GROUP_NAMES),
        default=-1,
    )
    if last_region_idx >= 0:
        insert_idx = last_region_idx + 1
    else:
        insert_idx = next(
            (i for i, item in enumerate(others) if AIRPORT_DIRECT_GROUP_PATTERN.search(str(get_name(item)))),
            len(others),
        )
    return others[:insert_idx] + chain_zone + others[insert_idx:]


def get_chain_ordering_spec():
    """Export canonical outer proxy-group ordering specification for downstream inheritance."""
    return {
        "version": EMBEDDED_MIHOMO_RULES_VERSION,
        "chain_group_order": list(CHAIN_GROUP_ORDER),
        "region_group_names": [r[0] for r in ROUTING_REGIONS] + ["🌍 其他地区"],
        "aux_and_base_groups": ["⚡ 自动测速", "🔄 故障转移", "🎯 手动选择", "国内网站", "漏网流量"],
        "airport_direct_pattern": AIRPORT_DIRECT_GROUP_PATTERN.pattern,
        "placement_rule": "after_last_region_or_before_airport_direct_when_no_regions",
    }


# ---------------------------------------------------------------------------
# 7. Idempotent Inline Chain Proxy Cloner (for injection / JS / testing)
# ---------------------------------------------------------------------------
def clone_chain_proxies(raw_proxies):
    """Idempotently clone eligible original proxies into 1+2 chain channels.

    - Preserves all original proxies untouched (including pre-chained nodes).
    - Deduplicates repeated original names safely (keeps first occurrence).
    - Skips announcements (ROUTING_INFO_EXCLUDE).
    - Skips nodes that already have a `dialer-proxy` (avoids 3-hop chains).
    - Skips existing chain copies (idempotent on repeated calls).
    """
    originals = []
    seen_names = set()
    eligible = []
    for p in raw_proxies or ():
        if not isinstance(p, dict):
            continue
        name = str(p.get("name", "")).strip()
        if not name or re.search(CHAIN_COPY_ANY_RE, name) or name in seen_names:
            continue
        seen_names.add(name)
        orig = copy.deepcopy(p)
        originals.append(orig)
        if not orig.get("dialer-proxy") and not re.search(ROUTING_INFO_EXCLUDE, name):
            eligible.append((name, orig))

    cloned = []
    for _, front_group, _, prefix, _ in CHAIN_CHANNELS:
        for name, orig in eligible:
            c = {**orig, "name": prefix + name, "dialer-proxy": front_group}
            cloned.append(c)
    return originals + cloned
# <<< VIAZEN_MIHOMO_RULES_END


SINGBOX_RULE_SET_SRS = {
    "private": "geosite/private.srs",
    "cn": "geosite/cn.srs",
    "cn-ip": "geoip/cn.srs",
    "openai": "geosite/openai.srs",
    "anthropic": "geosite/anthropic.srs",
    "google-gemini": "geosite/google-gemini.srs",
    "perplexity": "geosite/perplexity.srs",
    "tiktok": "geosite/tiktok.srs",
    "instagram": "geosite/instagram.srs",
    "facebook": "geosite/facebook.srs",
    "whatsapp": "geosite/whatsapp.srs",
    "line": "geosite/line.srs",
    "twitter": "geosite/twitter.srs",
    "youtube": "geosite/youtube.srs",
    "netflix": "geosite/netflix.srs",
    "netflix-ip": "geoip/netflix.srs",
    "disney": "geosite/disney.srs",
    "telegram": "geosite/telegram.srs",
    "telegram-ip": "geoip/telegram.srs",
    "github": "geosite/github.srs",
    "googlefcm": "geosite/googlefcm.srs",
    "google": "geosite/google.srs",
    "google-ip": "geoip/google.srs",
    "onedrive": "geosite/onedrive.srs",
    "microsoft": "geosite/microsoft.srs",
    "apple": "geosite/apple.srs",
    "steam": "geosite/steam.srs",
}


def normalize_mihomo_variant(value, default="standard"):
    v = str(value or "").strip().lower()
    if v in ("standard", "chain"):
        return v
    return default


def _yaml_q(text):
    return json.dumps(str(text),ensure_ascii=False)


def _format_clashmeta_proxies_yaml(proxies):
    if not proxies:
        return "proxies: []\n"
    return "proxies:\n" + "\n".join("  - " + json.dumps(p, ensure_ascii=False) for p in proxies) + "\n"


def _build_mihomo_yaml(*,variant="standard",provider_url=None,collection=None,domain="",active_nodes=None,custom_rules_base_url=None):
    """Build universal Clash Verge + OpenClash compatible Mihomo YAML (V1.1.0-RC4.2 Standard or Chain)."""
    if variant not in ("standard", "chain"):
        raise ValueError(f"Unsupported Mihomo variant: {variant!r}")
    is_chain = variant == "chain"
    active_regions, include_other = _select_active_regions(active_nodes)
    region_names=[name for name,_,_ in active_regions]+(["🌍 其他地区"] if include_other else [])
    ai_region_names=[name for name,_,ai_ok in active_regions if ai_ok]+(["🌍 其他地区"] if include_other else [])
    edition_label = "Chain" if is_chain else "Standard"
    prov_name = "viazen"
    chain_shared_prov = f"{prov_name}_chain_shared"
    chain_a_prov = f"{prov_name}_chain_a"
    chain_b_prov = f"{prov_name}_chain_b"
    lines=[
        f"# ViaZen {edition_label} {EMBEDDED_MIHOMO_RULES_VERSION} Universal Mihomo Routing Profile (ViaZen V2.0.2 · Clash Verge Rev / Clash Meta / ProjectClash)",
    ]
    if is_chain and provider_url:
        lines.extend([
            "# [Experimental] Chain Provider 版受 Mihomo 原生限制：单次刷新会触发 4 次订阅 HTTP 请求，",
            "# 且 override.dialer-proxy 会统一作用于订阅内全部节点（若订阅自带链式节点请改用 Chain Inline 或 Standard Provider）。",
        ])
    lines.extend([
        "mixed-port: 7890",
        "allow-lan: false",
        "mode: rule",
        "log-level: info",
        "unified-delay: true",
        "tcp-concurrent: true",
        "profile:",
        "  store-selected: true",
        "  store-fake-ip: true",
        "sniffer:",
        "  enable: true",
        "  force-dns-mapping: true",
        "  parse-pure-ip: true",
        "  sniff:",
        "    HTTP:",
        "      ports: [80, 8080-8880]",
        "    TLS:",
        "      ports: [443, 8443]",
        "    QUIC:",
        "      ports: [443, 8443]",
        "  skip-domain:",
        "    - 'Mijia Cloud'",
        "    - '+.push.apple.com'",
        "    - 'mtalk.google.com'",
        "dns:",
        "  enable: true",
        "  cache-algorithm: arc",
        "  enhanced-mode: fake-ip",
        "  fake-ip-range: 198.18.0.1/16",
        "  fake-ip-filter:",
        "    - '*.lan'",
        "    - '*.local'",
        "    - 'rule-set:private'",
        "    - 'rule-set:cn'",
        "    - 'localhost.ptlogin2.qq.com'",
        "    - '+.msftconnecttest.com'",
        "    - '+.msftncsi.com'",
        "    - 'captive.apple.com'",
        "    - 'connectivitycheck.gstatic.com'",
        "    - 'connectivitycheck.platform.hicloud.com'",
        "    - '+.push.apple.com'",
        "    - 'mtalk.google.com'",
        "    - '+.ntp.org'",
        "    - 'time.*.com'",
        "    - 'ntp.*.com'",
        "    - 'stun.*.*'",
        "    - 'stun.*.*.*'",
        "    - '+.stun.*.*'",
        "    - '+.stun.*.*.*'",
        "  default-nameserver:",
        "    - 223.5.5.5",
        "    - 119.29.29.29",
        "  proxy-server-nameserver:",
        "    - https://dns.alidns.com/dns-query",
        "    - https://doh.pub/dns-query",
        "  direct-nameserver:",
        "    - https://dns.alidns.com/dns-query",
        "    - https://doh.pub/dns-query",
        "  nameserver:",
        "    - https://cloudflare-dns.com/dns-query#默认出口",
        "    - https://dns.google/dns-query#默认出口",
        "  nameserver-policy:",
        "    'rule-set:private': system",
        "    '+.google.cn':",
        "      - https://cloudflare-dns.com/dns-query#默认出口",
        "      - https://dns.google/dns-query#默认出口",
        "    '+.googleapis.cn':",
        "      - https://cloudflare-dns.com/dns-query#默认出口",
        "      - https://dns.google/dns-query#默认出口",
        "    '+.cn':",
        "      - https://dns.alidns.com/dns-query",
        "      - https://doh.pub/dns-query",
        "    'rule-set:cn':",
        "      - https://dns.alidns.com/dns-query",
        "      - https://doh.pub/dns-query",
    ])
    if provider_url:
        col_slug = collection or "viazen-all"
        lines.extend([
            "proxy-providers:",
            f"  {prov_name}:",
            "    type: http",
            f"    url: {_yaml_q(provider_url)}",
            "    proxy: DIRECT",
            f"    path: {_yaml_q('./providers/'+col_slug+'.yaml')}",
            "    interval: 3600",
            "    health-check:",
            "      enable: true",
            "      url: https://www.gstatic.com/generate_204",
            "      interval: 300",
            "      timeout: 5000",
            "      lazy: true",
        ])
        if is_chain:
            for ch_key, front_name, _, ch_prefix, suffix in CHAIN_CHANNELS:
                lines.extend([
                    f"  {prov_name}{suffix}:",
                    "    type: http",
                    f"    url: {_yaml_q(provider_url)}",
                    "    proxy: DIRECT",
                    f"    path: {_yaml_q('./providers/' + col_slug + '-chain-' + ch_key + '.yaml')}",
                    "    interval: 3600",
                    "    override:",
                    f"      additional-prefix: {_yaml_q(ch_prefix)}",
                    f"      dialer-proxy: {_yaml_q(front_name)}",
                    "    health-check:",
                    "      enable: false",
                    "      url: https://www.gstatic.com/generate_204",
                    "      interval: 300",
                    "      timeout: 5000",
                    "      lazy: true",
                ])
    lines.append("proxy-groups:")
    group_blocks=[]

    def add_group(name,gtype,*,proxies=None,use_providers=None,include_all=False,flt=None,excl=None,extra=None):
        g_lines=[
            f"  - name: {_yaml_q(name)}",
            f"    type: {gtype}",
        ]
        if proxies:
            g_lines.append("    proxies:")
            for p_name in proxies:
                g_lines.append(f"      - {_yaml_q(p_name)}")
        if provider_url and use_providers:
            g_lines.append("    use:")
            for up in use_providers:
                g_lines.append(f"      - {up}")
        elif not provider_url and include_all:
            g_lines.append("    include-all-proxies: true")
        if flt:
            g_lines.append(f"    filter: {_yaml_q(flt)}")
        if excl:
            g_lines.append(f"    exclude-filter: {_yaml_q(excl)}")
        if extra:
            for k,v in extra.items():
                g_lines.append(f"    {k}: {v}")
        group_blocks.append((name,g_lines))

    chain_exits = ["🏠 共享出口", "🏠 独立出口 A", "🏠 独立出口 B"] if is_chain else []
    app_use = [prov_name]
    app_excl = _combine_exclude(CHAIN_COPY_ANY_RE, ROUTING_INFO_EXCLUDE) if is_chain else ROUTING_INFO_EXCLUDE
    base_use = [prov_name]
    base_excl_prefix = CHAIN_COPY_ANY_RE if is_chain else None

    def with_chain(head_items, *, has_direct=True):
        if has_direct:
            return [*head_items, *chain_exits, "DIRECT"]
        return [*head_items, *chain_exits]

    # 第一部分：常用总控 (01-02)
    add_group(
        "默认出口","select",
        proxies=with_chain(["⚡ 自动测速","🔄 故障转移",*region_names,"🎯 手动选择"]),
        use_providers=app_use,include_all=True,excl=app_excl,
    )
    add_group(
        "AI出口","select",
        proxies=with_chain(["默认出口","🎯 手动选择","⚡ 自动测速","🔄 故障转移",*ai_region_names],has_direct=False),
        use_providers=app_use,include_all=True,excl=app_excl,
    )
    # 第二部分：AI工具 (03-07)
    for ai_name,_,_ in ROUTING_AI_GROUPS:
        if ai_name == "Gemini":
            head = ["Google","AI出口","默认出口","🎯 手动选择","⚡ 自动测速","🔄 故障转移",*ai_region_names]
        else:
            head = ["AI出口","默认出口","🎯 手动选择","⚡ 自动测速","🔄 故障转移",*ai_region_names]
        add_group(ai_name,"select",proxies=with_chain(head),use_providers=app_use,include_all=True,excl=app_excl)
    # 第三部分：海外社媒 (08-14) + 第四部分：流媒体 (15-17)
    for svc_name in (
        "TikTok","Instagram","Facebook","WhatsApp","LINE","Telegram","X",
        "YouTube","Netflix","Disney+",
    ):
        add_group(
            svc_name,"select",
            proxies=with_chain(["默认出口","⚡ 自动测速","🔄 故障转移",*region_names,"🎯 手动选择"]),
            use_providers=app_use,include_all=True,excl=app_excl,
        )
    # 第五部分：国际服务 (18-23)
    add_group(
        "Google","select",
        proxies=with_chain(["AI出口","默认出口","⚡ 自动测速","🔄 故障转移",*region_names,"🎯 手动选择"]),
        use_providers=app_use,include_all=True,excl=app_excl,
    )
    add_group(
        "Google FCM","select",
        proxies=with_chain(["Google","默认出口","⚡ 自动测速","🔄 故障转移",*region_names,"🎯 手动选择"]),
        use_providers=app_use,include_all=True,excl=app_excl,
    )
    add_group(
        "Microsoft","select",
        proxies=with_chain(["默认出口","⚡ 自动测速","🔄 故障转移",*region_names,"🎯 手动选择"]),
        use_providers=app_use,include_all=True,excl=app_excl,
    )
    add_group(
        "OneDrive","select",
        proxies=with_chain(["Microsoft","默认出口","⚡ 自动测速","🔄 故障转移",*region_names,"🎯 手动选择"]),
        use_providers=app_use,include_all=True,excl=app_excl,
    )
    for svc_name in ("Apple","GitHub"):
        add_group(
            svc_name,"select",
            proxies=with_chain(["默认出口","⚡ 自动测速","🔄 故障转移",*region_names,"🎯 手动选择"]),
            use_providers=app_use,include_all=True,excl=app_excl,
        )
    # 第六部分：游戏服务 (24-25)
    add_group(
        "Steam社区","select",
        proxies=with_chain(["默认出口","⚡ 自动测速","🔄 故障转移",*region_names,"🎯 手动选择"]),
        use_providers=app_use,include_all=True,excl=app_excl,
    )
    add_group("Steam下载","select",proxies=["DIRECT","默认出口","⚡ 自动测速","🎯 手动选择"])
    # 第七部分：国家及地区自动测速 (26-35)
    hc={"url":"https://www.gstatic.com/generate_204","interval":300,"lazy":"true","empty-fallback":"REJECT","tolerance":50}
    hc_fb={"url":"https://www.gstatic.com/generate_204","interval":300,"lazy":"true","empty-fallback":"REJECT"}
    for r_name,r_pat,_ in active_regions:
        add_group(
            r_name,"url-test",
            use_providers=base_use,include_all=True,
            flt=r_pat,excl=_combine_exclude(base_excl_prefix,routing_region_exclude_pattern(r_name)),
            extra=hc,
        )
    if include_other:
        add_group(
            "🌍 其他地区","url-test",
            use_providers=base_use,include_all=True,
            excl=_combine_exclude(base_excl_prefix,ROUTING_OTHER_EXCLUDE),
            extra=hc,
        )
    # 第八部分：链式代理（仅增强版，36-41）
    if is_chain:
        front_proxies = ["REJECT","DIRECT","⚡ 自动测速","🔄 故障转移",*region_names]
        front_excl = _combine_exclude(CHAIN_COPY_ANY_RE,ROUTING_INFO_EXCLUDE)
        copy_filter_map = {
            "shared": (chain_shared_prov, CHAIN_COPY_SHARED_RE),
            "a": (chain_a_prov, CHAIN_COPY_A_RE),
            "b": (chain_b_prov, CHAIN_COPY_B_RE),
        }
        for ch_key, front_name, exit_name, _, _ in CHAIN_CHANNELS:
            ch_prov, ch_filter = copy_filter_map[ch_key]
            add_group(
                front_name,"select",
                proxies=front_proxies,
                use_providers=base_use,include_all=True,excl=front_excl,
            )
            add_group(
                exit_name,"select",
                use_providers=[ch_prov],include_all=True,
                flt=(None if provider_url else ch_filter),
                excl=ROUTING_INFO_EXCLUDE,
                extra={"empty-fallback":"REJECT"},
            )
    # 第九部分：辅助策略 (42-44 / 36-38)
    base_only_excl = _combine_exclude(base_excl_prefix, ROUTING_INFO_EXCLUDE)
    add_group("⚡ 自动测速","url-test",use_providers=base_use,include_all=True,excl=base_only_excl,extra=hc)
    add_group("🔄 故障转移","fallback",use_providers=base_use,include_all=True,excl=base_only_excl,extra=hc_fb)
    add_group("🎯 手动选择","select",use_providers=base_use,include_all=True,excl=base_only_excl,extra={"empty-fallback":"REJECT"})
    # 第十部分：基础分流 (45-46 / 39-40)
    add_group("国内网站","select",proxies=["DIRECT","默认出口","⚡ 自动测速","🎯 手动选择"])
    add_group("漏网流量","select",proxies=["默认出口","DIRECT","⚡ 自动测速","🎯 手动选择"])
    if is_chain:
        group_blocks=reorder_chain_proxy_groups(group_blocks,name_getter=lambda item:item[0])
    for _,g_lines in group_blocks:
        lines.extend(g_lines)

    lines.append("rule-providers:")
    for rname,beh,meta_rel in ROUTING_RULE_SETS:
        url=f"https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/meta/geo/{meta_rel}"
        lines.extend([
            f"  {rname}:",
            "    type: http",
            f"    behavior: {beh}",
            "    format: mrs",
            f"    url: {url}",
            f"    path: ./rule_provider/{rname}.mrs",
            "    interval: 86400",
            "    proxy: 默认出口",
        ])
    if custom_rules_base_url:
        cbase = custom_rules_base_url.rstrip("/")
        for cname in ("custom-reject", "custom-direct", "custom-proxy"):
            slug = cname.split("-", 1)[1]
            lines.extend([
                f"  {cname}:",
                "    type: http",
                "    behavior: classical",
                "    format: yaml",
                f"    url: {_yaml_q(f'{cbase}/{slug}.yaml')}",
                f"    path: ./rule_provider/{cname}.yaml",
                "    interval: 86400",
                "    proxy: 默认出口",
            ])
    else:
        lines.extend([
            "  # 可选个人自定义远程规则入口（待 https://rules.example.invalid/custom/ 线上发布后取消注释启用）：",
            "  # custom-reject:",
            "  #   type: http",
            "  #   behavior: classical",
            "  #   format: yaml",
            '  #   url: "https://rules.example.invalid/custom/reject.yaml"',
            "  #   path: ./rule_provider/custom-reject.yaml",
            "  #   interval: 86400",
            "  #   proxy: 默认出口",
            "  # custom-direct:",
            "  #   type: http",
            "  #   behavior: classical",
            "  #   format: yaml",
            '  #   url: "https://rules.example.invalid/custom/direct.yaml"',
            "  #   path: ./rule_provider/custom-direct.yaml",
            "  #   interval: 86400",
            "  #   proxy: 默认出口",
            "  # custom-proxy:",
            "  #   type: http",
            "  #   behavior: classical",
            "  #   format: yaml",
            '  #   url: "https://rules.example.invalid/custom/proxy.yaml"',
            "  #   path: ./rule_provider/custom-proxy.yaml",
            "  #   interval: 86400",
            "  #   proxy: 默认出口",
        ])

    lines.append("rules:")
    rules=[
        "RULE-SET,private,DIRECT",
        "IP-CIDR,10.0.0.0/8,DIRECT,no-resolve",
        "IP-CIDR,172.16.0.0/12,DIRECT,no-resolve",
        "IP-CIDR,192.168.0.0/16,DIRECT,no-resolve",
        "IP-CIDR,127.0.0.0/8,DIRECT,no-resolve",
        "IP-CIDR,169.254.0.0/16,DIRECT,no-resolve",
        "IP-CIDR6,::1/128,DIRECT,no-resolve",
        "IP-CIDR6,fc00::/7,DIRECT,no-resolve",
        "IP-CIDR6,fe80::/10,DIRECT,no-resolve",
    ]
    if domain and not ip_identity(domain):
        rules.append(f"DOMAIN,{domain},DIRECT")
    elif not provider_url:
        lines.extend(f"  - {_yaml_q(r)}" for r in rules)
        lines.append("  # __VIAZEN_SELF_HOST__")
        rules=[]
    if custom_rules_base_url:
        rules.extend([
            "RULE-SET,custom-reject,REJECT",
            "RULE-SET,custom-direct,DIRECT",
            "RULE-SET,custom-proxy,默认出口",
        ])
    else:
        lines.extend(f"  - {_yaml_q(r)}" for r in rules)
        lines.extend([
            '  # - "RULE-SET,custom-reject,REJECT"',
            '  # - "RULE-SET,custom-direct,DIRECT"',
            '  # - "RULE-SET,custom-proxy,默认出口"',
        ])
        rules=[]
    for dom in ROUTING_STEAM_DL_DOMAINS:
        rules.append(f"DOMAIN-SUFFIX,{dom},Steam下载")
    # Option A: reject QUIC (UDP/443) for AI & Google Auth domains/rule-sets BEFORE proxy rules
    ai_clauses=[f"(DOMAIN-SUFFIX,{d})" for d in ROUTING_GOOGLE_AUTH_QUIC_DOMAINS]
    for _,doms,rs in ROUTING_AI_GROUPS:
        ai_clauses.extend(f"(DOMAIN-SUFFIX,{d})" for d in doms)
        if rs:
            ai_clauses.append(f"(RULE-SET,{rs})")
    rules.append(f"AND,((NETWORK,udp),(DST-PORT,443),(OR,({','.join(ai_clauses)}))),REJECT")
    for ai_name,doms,rs in ROUTING_AI_GROUPS:
        clauses=[*(f"(DOMAIN-SUFFIX,{d})" for d in doms),*([f"(RULE-SET,{rs})"] if rs else [])]
        rules.append(f"OR,({','.join(clauses)}),{ai_name}")
    tt_clauses=[*(f"(DOMAIN-SUFFIX,{d})" for d in ROUTING_TIKTOK_DOMAINS),"(RULE-SET,tiktok)"]
    rules.append(f"OR,({','.join(tt_clauses)}),TikTok")
    for soc_name,doms,rs in ROUTING_SOCIAL_GROUPS:
        s_clauses=[*(f"(DOMAIN-SUFFIX,{d})" for d in doms),*([f"(RULE-SET,{rs})"] if rs else [])]
        rules.append(f"OR,({','.join(s_clauses)}),{soc_name}")
    for dom in ROUTING_X_DOMAINS:
        rules.append(f"DOMAIN-SUFFIX,{dom},X")
    rules.append("RULE-SET,twitter,X")
    yt_clauses=[*(f"(DOMAIN-SUFFIX,{d})" for d in ROUTING_YOUTUBE_FALLBACK_DOMAINS),"(RULE-SET,youtube)"]
    rules.append(f"OR,({','.join(yt_clauses)}),YouTube")
    rules.extend([
        "RULE-SET,netflix,Netflix",
        "RULE-SET,disney,Disney+",
        "RULE-SET,telegram,Telegram",
    ])
    fcm_clauses=[*(f"(DOMAIN-SUFFIX,{d})" for d in ROUTING_GOOGLE_FCM_DOMAINS),"(RULE-SET,googlefcm)"]
    rules.append(f"OR,({','.join(fcm_clauses)}),Google FCM")
    google_clauses=[*(f"(DOMAIN-SUFFIX,{d})" for d in ROUTING_GOOGLE_FALLBACK_DOMAINS),"(RULE-SET,google)"]
    rules.append(f"OR,({','.join(google_clauses)}),Google")
    od_clauses=[*(f"(DOMAIN-SUFFIX,{d})" for d in ROUTING_ONEDRIVE_DOMAINS),"(RULE-SET,onedrive)"]
    rules.append(f"OR,({','.join(od_clauses)}),OneDrive")
    cn_clauses=[*(f"(DOMAIN-SUFFIX,{d})" for d in ROUTING_CN_FALLBACK_DOMAINS),"(RULE-SET,cn)"]
    rules.extend([
        "RULE-SET,microsoft,Microsoft",
        "RULE-SET,apple,Apple",
        "RULE-SET,github,GitHub",
        "RULE-SET,steam,Steam社区",
        f"OR,({','.join(cn_clauses)}),国内网站",
        "RULE-SET,telegram-ip,Telegram,no-resolve",
        "RULE-SET,google-ip,Google,no-resolve",
        "RULE-SET,netflix-ip,Netflix,no-resolve",
        "RULE-SET,cn-ip,国内网站",
        "MATCH,漏网流量",
    ])
    for r in rules:
        lines.append(f"  - {_yaml_q(r)}")
    return "\n".join(lines)+"\n"


def order_mihomo_chain_groups_yaml(yaml_text):
    """Ensure outer proxy-groups follow core reorder_chain_proxy_groups() without modifying inner proxies."""
    marker = "\nproxy-groups:\n"
    if marker not in yaml_text or "\nrule-providers:\n" not in yaml_text:
        return yaml_text
    head, rest = yaml_text.split(marker, 1)
    section, tail = rest.split("\nrule-providers:\n", 1)
    entries = []
    cur_name = None
    cur_lines = []
    for ln in section.splitlines():
        if ln.startswith("  - name: "):
            if cur_name is not None:
                entries.append((cur_name, "\n".join(cur_lines)))
            raw_n = ln[len("  - name: "):].strip()
            try:
                cur_name = json.loads(raw_n)
            except ValueError:
                cur_name = raw_n.strip("\"'")
            cur_lines = [ln]
        elif cur_name is not None:
            cur_lines.append(ln)
    if cur_name is not None:
        entries.append((cur_name, "\n".join(cur_lines)))
    if not any(n in CHAIN_GROUP_NAME_SET for n, _ in entries):
        return yaml_text
    ordered = reorder_chain_proxy_groups(entries, name_getter=lambda item: item[0])
    return head + marker + "\n".join(blk for _, blk in ordered) + "\nrule-providers:\n" + tail


def build_mihomo_profile_yaml(domain,exposed,collection,collection_secret,*,active_nodes=None,variant="standard",inline_proxies=None,custom_rules_base_url=None):
    if variant not in ("standard", "chain"):
        raise ValueError(f"Unsupported Mihomo variant: {variant!r}")
    if variant == "chain":
        cloned = clone_chain_proxies(inline_proxies or [])
        names = [str(p.get("name", "")).strip() for p in cloned if isinstance(p, dict)] if cloned else (active_nodes if active_nodes is not None else ([] if inline_proxies is not None else None))
        body = order_mihomo_chain_groups_yaml(_build_mihomo_yaml(variant="chain",provider_url=None,collection=None,domain=domain,active_nodes=names,custom_rules_base_url=custom_rules_base_url))
        return _format_clashmeta_proxies_yaml(cloned) + body
    provider_url=f"https://{url_host(domain)}:{exposed}/{collection_secret}/mihomo-provider"
    return _build_mihomo_yaml(variant="standard",provider_url=provider_url,collection=collection,domain=domain,active_nodes=active_nodes,custom_rules_base_url=custom_rules_base_url)


def build_mihomo_share_suffix_yaml(*,active_nodes=None,variant="standard",custom_rules_base_url=None):
    yaml_text=_build_mihomo_yaml(variant=variant,provider_url=None,collection=None,domain="",active_nodes=active_nodes,custom_rules_base_url=custom_rules_base_url)
    return order_mihomo_chain_groups_yaml(yaml_text) if variant=="chain" else yaml_text


_MIHOMO_GROUPS_JS = r"""
const parseClashMetaProxies = yamlText => {
    if (typeof yamlText !== "string" || !yamlText.trim()) return [];
    if (typeof ProxyUtils !== "undefined" && ProxyUtils && ProxyUtils.yaml && typeof ProxyUtils.yaml.safeLoad === "function") {
        try {
            const doc = ProxyUtils.yaml.safeLoad(yamlText);
            if (doc && Array.isArray(doc.proxies)) {
                return doc.proxies.filter(p => p && typeof p === "object" && !Array.isArray(p));
            }
        } catch {}
    }
    const lines = yamlText.split(/\r?\n/);
    let inProxies = false;
    const items = [];
    let currentLines = null;
    const flushBlock = () => {
        if (!currentLines || !currentLines.length) return;
        const first = currentLines[0].trim();
        if (first.startsWith("{") && currentLines.length === 1) {
            try {
                const obj = JSON.parse(first);
                if (obj && typeof obj === "object") items.push(obj);
            } catch {}
            currentLines = null;
            return;
        }
        const parseScalar = raw => {
            const s = raw.trim();
            if (s === "" || s === "null" || s === "~") return null;
            if (s === "true") return true;
            if (s === "false") return false;
            if (/^-?\d+$/.test(s)) {
                const n = Number(s);
                if (Number.isSafeInteger(n)) return n;
            }
            if (/^-?\d+\.\d+$/.test(s)) return Number(s);
            if (s.startsWith('"') && s.endsWith('"')) {
                try { return JSON.parse(s); } catch { return s.slice(1, -1); }
            }
            if (s.startsWith("'") && s.endsWith("'")) {
                return s.slice(1, -1).replace(/''/g, "'");
            }
            if ((s.startsWith("[") && s.endsWith("]")) || (s.startsWith("{") && s.endsWith("}"))) {
                try { return JSON.parse(s); } catch {}
                if (s.startsWith("[") && s.endsWith("]")) {
                    const inner = s.slice(1, -1).trim();
                    return inner ? inner.split(",").map(v => parseScalar(v)) : [];
                }
            }
            return s;
        };
        const parseBlock = (blockLines, idx, baseIndent) => {
            const isSeq = idx < blockLines.length && blockLines[idx].trim().startsWith("- ");
            if (isSeq) {
                const arr = [];
                while (idx < blockLines.length) {
                    const ln = blockLines[idx];
                    if (!ln.trim() || ln.trim().startsWith("#")) { idx++; continue; }
                    const ind = ln.search(/\S/);
                    if (ind < baseIndent) break;
                    const mSeq = /^\s*-\s*(.*)$/.exec(ln);
                    if (!mSeq) break;
                    arr.push(parseScalar(mSeq[1]));
                    idx++;
                }
                return [arr, idx];
            }
            const obj = {};
            while (idx < blockLines.length) {
                const ln = blockLines[idx];
                if (!ln.trim() || ln.trim().startsWith("#")) { idx++; continue; }
                const ind = ln.search(/\S/);
                if (ind < baseIndent) break;
                const mKv = /^([^:]+?)\s*:\s*(.*)$/.exec(ln.trim());
                if (!mKv) { idx++; continue; }
                const key = String(parseScalar(mKv[1]));
                const rest = mKv[2];
                if (rest === "") {
                    let nextIdx = idx + 1;
                    while (nextIdx < blockLines.length && (!blockLines[nextIdx].trim() || blockLines[nextIdx].trim().startsWith("#"))) nextIdx++;
                    if (nextIdx < blockLines.length && blockLines[nextIdx].search(/\S/) > ind) {
                        const [child, afterIdx] = parseBlock(blockLines, nextIdx, blockLines[nextIdx].search(/\S/));
                        obj[key] = child;
                        idx = afterIdx;
                    } else {
                        obj[key] = null;
                        idx++;
                    }
                } else {
                    obj[key] = parseScalar(rest);
                    idx++;
                }
            }
            return [obj, idx];
        };
        const normalized = currentLines.map((ln, i) => i === 0 ? "  " + ln.replace(/^\s*-\s*/, "") : ln);
        const minInd = Math.min(...normalized.filter(l => l.trim()).map(l => l.search(/\S/)));
        const [parsed] = parseBlock(normalized, 0, minInd);
        if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) items.push(parsed);
        currentLines = null;
    };
    for (const line of lines) {
        if (!inProxies) {
            if (/^proxies:\s*$/.test(line)) { inProxies = true; }
            else if (/^proxies:\s*\[\]\s*$/.test(line)) { return []; }
            continue;
        }
        if (/^[A-Za-z0-9_-]+:/.test(line)) {
            flushBlock();
            break;
        }
        if (!line.trim() || line.trim().startsWith("#")) continue;
        if (/^\s{0,4}-\s*(?:\S|$)/.test(line)) {
            flushBlock();
            const afterDash = line.replace(/^\s{0,4}-\s*/, "");
            currentLines = afterDash ? [afterDash] : [];
        } else if (currentLines !== null) {
            currentLines.push(line);
        }
    }
    flushBlock();
    return items;
};

const cloneChainProxies = (rawProxies, spec) => {
    const infoRe = spec.infoExclRe ? new RegExp(spec.infoExclRe, "i") : null;
    const chainAnyRe = spec.chainCopyAnyRe ? new RegExp(spec.chainCopyAnyRe) : null;
    const originals = [];
    const seen = new Set();
    const eligible = [];
    for (const p of (Array.isArray(rawProxies) ? rawProxies : [])) {
        if (!p || typeof p !== "object" || Array.isArray(p)) continue;
        const name = String(p.name || "").trim();
        if (!name || (chainAnyRe && chainAnyRe.test(name)) || seen.has(name)) continue;
        seen.add(name);
        const orig = JSON.parse(JSON.stringify(p));
        originals.push(orig);
        if (!orig["dialer-proxy"] && !(infoRe && infoRe.test(name))) {
            eligible.push([name, orig]);
        }
    }
    const cloned = [];
    for (const ch of (spec.chainChannels || [])) {
        for (const [name, orig] of eligible) {
            const copyName = ch.prefix + name;
            if (seen.has(copyName)) continue;
            const copyObj = JSON.parse(JSON.stringify(orig));
            copyObj.name = copyName;
            copyObj["dialer-proxy"] = ch.front;
            cloned.push(copyObj);
        }
    }
    return originals.concat(cloned);
};

const formatClashMetaProxiesYaml = proxies => {
    if (!Array.isArray(proxies) || !proxies.length) return "proxies: []\n";
    return "proxies:\n" + proxies.map(p => "  - " + JSON.stringify(p)).join("\n") + "\n";
};

const reorderChainProxyGroups = (groupBlocks, spec) => {
    const seq = Array.isArray(groupBlocks) ? groupBlocks : [];
    const oSpec = (spec && spec.orderingSpec) || {};
    const chainOrder = Array.isArray(oSpec.chain_group_order)
        ? oSpec.chain_group_order
        : (spec.chainChannels || []).flatMap(ch => [ch.front, ch.exit]);
    const chainSet = new Set(chainOrder);
    const regionSet = new Set(
        Array.isArray(oSpec.region_group_names)
            ? oSpec.region_group_names
            : (spec.regions || []).map(r => r.name).concat([(spec.labels && spec.labels.other) || "🌍 其他地区"])
    );
    const airportRe = oSpec.airport_direct_pattern ? new RegExp(oSpec.airport_direct_pattern) : /机场直选|直选节点|原机场节点/;
    const byName = new Map();
    const others = [];
    for (const item of seq) {
        if (chainSet.has(item.name)) {
            if (!byName.has(item.name)) byName.set(item.name, item);
        } else {
            others.push(item);
        }
    }
    if (!byName.size) return seq;
    const chainZone = chainOrder.filter(n => byName.has(n)).map(n => byName.get(n));
    let lastRegionIdx = -1;
    for (let i = 0; i < others.length; i++) {
        if (regionSet.has(others[i].name)) lastRegionIdx = i;
    }
    let insertIdx;
    if (lastRegionIdx >= 0) {
        insertIdx = lastRegionIdx + 1;
    } else {
        insertIdx = others.findIndex(item => airportRe.test(String(item.name || "")));
        if (insertIdx < 0) insertIdx = others.length;
    }
    return others.slice(0, insertIdx).concat(chainZone, others.slice(insertIdx));
};

const renderViazenMihomoGroups = (names, isProvider, spec, variant = "standard") => {
    if (variant !== "standard" && variant !== "chain") {
        throw new Error("Unsupported Mihomo variant: " + variant);
    }
    const isChain = variant === "chain";
    const q = s => JSON.stringify(String(s));
    const infoRe = spec.infoExclRe ? new RegExp(spec.infoExclRe, "i") : null;
    const chainAnyRe = spec.chainCopyAnyRe ? new RegExp(spec.chainCopyAnyRe) : null;
    const validNames = Array.isArray(names)
        ? names.map(n => String(n || "").trim()).filter(n => n && !(infoRe && infoRe.test(n)) && !(chainAnyRe && chainAnyRe.test(n)))
        : [];
    const active = [];
    const matched = new Set();
    if (validNames.length > 0) {
        for (const r of spec.regions) {
            const re = new RegExp(r.re, "i");
            const ex = r.exclRe ? new RegExp(r.exclRe, "i") : null;
            const hits = validNames.filter(n => re.test(n) && !(ex && ex.test(n)));
            if (hits.length) {
                active.push(r);
                hits.forEach(n => matched.add(n));
            }
        }
    }
    const includeOther = validNames.length > 0 && validNames.some(n => !matched.has(n));
    const L = spec.labels;
    const regionNames = active.map(r => r.name).concat(includeOther ? [L.other] : []);
    const aiRegionNames = active.filter(r => r.ai).map(r => r.name).concat(includeOther ? [L.other] : []);
    const chainExits = isChain ? (spec.chainChannels || []).map(ch => ch.exit) : [];
    const withChain = (head, hasDirect = true) => hasDirect ? [...head, ...chainExits, "DIRECT"] : [...head, ...chainExits];
    const appUse = ["viazen"];
    const appExcl = isChain ? spec.appExclChain : spec.infoExcl;
    const baseUse = ["viazen"];
    const groupBlocks = [];
    const addGroup = (name, gtype, proxies, useProviders, includeAll, flt, excl, extra) => {
        const gLines = [
            "  - name: " + q(name),
            "    type: " + gtype,
        ];
        if (proxies && proxies.length) {
            gLines.push("    proxies:");
            for (const p of proxies) gLines.push("      - " + q(p));
        }
        if (isProvider && useProviders && useProviders.length) {
            gLines.push("    use:");
            for (const up of useProviders) gLines.push("      - " + up);
        } else if (!isProvider && includeAll) {
            gLines.push("    include-all-proxies: true");
        }
        if (flt) gLines.push("    filter: " + q(flt));
        if (excl) gLines.push("    exclude-filter: " + q(excl));
        if (extra) for (const [k, v] of Object.entries(extra)) gLines.push("    " + k + ": " + v);
        groupBlocks.push({ name, lines: gLines });
    };
    const hc = { url: "https://www.gstatic.com/generate_204", interval: 300, lazy: "true", "empty-fallback": "REJECT", tolerance: 50 };
    const hcfb = { url: "https://www.gstatic.com/generate_204", interval: 300, lazy: "true", "empty-fallback": "REJECT" };
    addGroup(L.def, "select", withChain([L.auto, L.fb, ...regionNames, L.manual]), appUse, true, null, appExcl);
    addGroup(L.ai, "select", withChain([L.def, L.manual, L.auto, L.fb, ...aiRegionNames], false), appUse, true, null, appExcl);
    for (const ai of spec.aiGroups) {
        const head = ai === "Gemini"
            ? [L.google, L.ai, L.def, L.manual, L.auto, L.fb, ...aiRegionNames]
            : [L.ai, L.def, L.manual, L.auto, L.fb, ...aiRegionNames];
        addGroup(ai, "select", withChain(head), appUse, true, null, appExcl);
    }
    for (const svc of spec.socialStreamServices) {
        addGroup(svc, "select", withChain([L.def, L.auto, L.fb, ...regionNames, L.manual]), appUse, true, null, appExcl);
    }
    addGroup(L.google, "select", withChain([L.ai, L.def, L.auto, L.fb, ...regionNames, L.manual]), appUse, true, null, appExcl);
    addGroup(L.googleFcm, "select", withChain([L.google, L.def, L.auto, L.fb, ...regionNames, L.manual]), appUse, true, null, appExcl);
    addGroup(L.microsoft, "select", withChain([L.def, L.auto, L.fb, ...regionNames, L.manual]), appUse, true, null, appExcl);
    addGroup(L.onedrive, "select", withChain([L.microsoft, L.def, L.auto, L.fb, ...regionNames, L.manual]), appUse, true, null, appExcl);
    for (const svc of spec.intlTailServices) {
        addGroup(svc, "select", withChain([L.def, L.auto, L.fb, ...regionNames, L.manual]), appUse, true, null, appExcl);
    }
    addGroup(L.steamCommunity, "select", withChain([L.def, L.auto, L.fb, ...regionNames, L.manual]), appUse, true, null, appExcl);
    addGroup(L.steamDl, "select", ["DIRECT", L.def, L.auto, L.manual], null, false);
    for (const r of active) {
        addGroup(r.name, "url-test", null, baseUse, true, r.pat, isChain ? r.chainExcl : r.excl, hc);
    }
    if (includeOther) {
        addGroup(L.other, "url-test", null, baseUse, true, null, isChain ? spec.otherExclChain : spec.otherExcl, hc);
    }
    if (isChain) {
        const frontProxies = ["REJECT", "DIRECT", L.auto, L.fb, ...regionNames];
        for (const ch of (spec.chainChannels || [])) {
            addGroup(ch.front, "select", frontProxies, baseUse, true, null, spec.baseExclChain);
            addGroup(ch.exit, "select", null, [ch.prov], true, isProvider ? null : ch.filter, spec.infoExcl, { "empty-fallback": "REJECT" });
        }
    }
    const baseExcl = isChain ? spec.baseExclChain : spec.infoExcl;
    addGroup(L.auto, "url-test", null, baseUse, true, null, baseExcl, hc);
    addGroup(L.fb, "fallback", null, baseUse, true, null, baseExcl, hcfb);
    addGroup(L.manual, "select", null, baseUse, true, null, baseExcl, { "empty-fallback": "REJECT" });
    addGroup(L.cn, "select", ["DIRECT", L.def, L.auto, L.manual], null, false);
    addGroup(L.final, "select", [L.def, "DIRECT", L.auto, L.manual], null, false);
    const orderedBlocks = isChain ? reorderChainProxyGroups(groupBlocks, spec) : groupBlocks;
    const lines = ["proxy-groups:"];
    for (const blk of orderedBlocks) {
        for (const ln of blk.lines) lines.push(ln);
    }
    return lines.join("\n") + "\n";
};
"""


def _mihomo_dynamic_spec():
    base_std = build_mihomo_share_suffix_yaml(variant="standard")
    head_std, rest_std = base_std.split("proxy-groups:\n", 1)
    _, tail = rest_std.split("rule-providers:\n", 1)
    base_chn = build_mihomo_share_suffix_yaml(variant="chain")
    head_chn, _ = base_chn.split("proxy-groups:\n", 1)
    return {
        "headStandard": head_std,
        "headChain": head_chn,
        "tail": "rule-providers:\n" + tail,
        "labels": {
            "def": "默认出口",
            "ai": "AI出口",
            "google": "Google",
            "googleFcm": "Google FCM",
            "microsoft": "Microsoft",
            "onedrive": "OneDrive",
            "steamCommunity": "Steam社区",
            "steamDl": "Steam下载",
            "auto": "⚡ 自动测速",
            "fb": "🔄 故障转移",
            "manual": "🎯 手动选择",
            "other": "🌍 其他地区",
            "cn": "国内网站",
            "final": "漏网流量",
        },
        "aiGroups": [n for n, _, _ in ROUTING_AI_GROUPS],
        "socialStreamServices": [
            "TikTok", "Instagram", "Facebook", "WhatsApp", "LINE", "Telegram", "X",
            "YouTube", "Netflix", "Disney+",
        ],
        "intlTailServices": ["Apple", "GitHub"],
        "chainChannels": [
            {
                "key": k,
                "front": f,
                "exit": e,
                "prefix": p,
                "prov": "viazen" + s,
                "filter": {"shared": CHAIN_COPY_SHARED_RE, "a": CHAIN_COPY_A_RE, "b": CHAIN_COPY_B_RE}[k],
            }
            for k, f, e, p, s in CHAIN_CHANNELS
        ],
        "chainCopyAnyRe": CHAIN_COPY_ANY_RE,
        "infoExcl": ROUTING_INFO_EXCLUDE,
        "infoExclRe": ROUTING_INFO_EXCLUDE[4:] if ROUTING_INFO_EXCLUDE.startswith("(?i)") else ROUTING_INFO_EXCLUDE,
        "appExclChain": _combine_exclude(CHAIN_COPY_ANY_RE, ROUTING_INFO_EXCLUDE),
        "baseExclChain": _combine_exclude(CHAIN_COPY_ANY_RE, ROUTING_INFO_EXCLUDE),
        "regions": [
            {
                "name": n,
                "pat": p,
                "re": p[4:] if p.startswith("(?i)") else p,
                "excl": routing_region_exclude_pattern(n) or "",
                "exclRe": (routing_region_exclude_pattern(n) or "").removeprefix("(?i)"),
                "chainExcl": _combine_exclude(CHAIN_COPY_ANY_RE, routing_region_exclude_pattern(n) or ""),
                "ai": ai_ok,
            }
            for n, p, ai_ok in ROUTING_REGIONS
        ],
        "otherExcl": ROUTING_OTHER_EXCLUDE,
        "otherExclChain": _combine_exclude(CHAIN_COPY_ANY_RE, ROUTING_OTHER_EXCLUDE),
        "orderingSpec": get_chain_ordering_spec(),
    }


def build_mihomo_router_script():
    """Return Sub-Store File Script Operator that renders live Mihomo Standard (Provider) or Chain (Inline) YAML."""
    return (
        "const SPEC = " + json.dumps(_mihomo_dynamic_spec(), ensure_ascii=False) + ";\n"
        + _MIHOMO_GROUPS_JS + "\n"
        """async function operator(input) {
    const opts = (input && input.$options) || (typeof $options !== 'undefined' && $options) || {};
    const col = String(opts.col || '').trim();
    const domain = String(opts.domain || '').trim();
    const port = String(opts.port || '').trim();
    const variant = String(opts.variant || 'standard').trim().toLowerCase();
    if (!col || !domain || !port) throw new Error('missing collection/domain/port parameter');
    if (variant !== 'standard' && variant !== 'chain') throw new Error('unsupported variant: ' + variant);
    const isIp = s => /^[0-9.]+$/.test(s) || s.includes(':');
    const selfRule = (domain && !isIp(domain)) ? `  - ${JSON.stringify('DOMAIN,' + domain + ',DIRECT')}\\n` : '';
    let rendered;
    if (variant === 'chain') {
        const rawYaml = await produceArtifact({ type: 'collection', name: col, platform: 'ClashMeta', noFlow: true });
        if (typeof rawYaml !== 'string') throw new Error('unexpected ClashMeta collection output');
        const rawProxies = parseClashMetaProxies(rawYaml);
        const cloned = cloneChainProxies(rawProxies, SPEC);
        const origNames = rawProxies.map(p => String((p && p.name) || '').trim()).filter(Boolean);
        const proxiesBlock = formatClashMetaProxiesYaml(cloned);
        rendered = proxiesBlock + SPEC.headChain + renderViazenMihomoGroups(origNames, false, SPEC, 'chain') + SPEC.tail.replace('  # __VIAZEN_SELF_HOST__\\n', selfRule);
    } else {
        const raw = await produceArtifact({ type: 'collection', name: col, platform: 'JSON', noFlow: true });
        const parsed = typeof raw === 'string' ? JSON.parse(raw) : raw;
        if (!Array.isArray(parsed)) throw new Error('unexpected JSON collection output');
        const names = parsed.map(n => (n && typeof n === 'object' && n.name) ? String(n.name).trim() : '').filter(Boolean);
        const urlHost = (domain.includes(':') && !domain.startsWith('[')) ? `[${domain}]` : domain;
        const providerUrl = `https://${urlHost}:${port}/__VIAZEN_COL_SECRET__/mihomo-provider`;
        const providerBlock = [
            'proxy-providers:',
            '  viazen:',
            '    type: http',
            `    url: ${JSON.stringify(providerUrl)}`,
            '    proxy: DIRECT',
            `    path: ${JSON.stringify('./providers/' + col + '.yaml')}`,
            '    interval: 3600',
            '    health-check:',
            '      enable: true',
            '      url: https://www.gstatic.com/generate_204',
            '      interval: 300',
            '      timeout: 5000',
            '      lazy: true',
            '',
        ].join('\\n');
        rendered = SPEC.headStandard + providerBlock + renderViazenMihomoGroups(names, true, SPEC, 'standard') + SPEC.tail.replace('  # __VIAZEN_SELF_HOST__\\n', selfRule);
    }
    if (input && typeof input === 'object' && '$content' in input) {
        input.$content = rendered;
        return input;
    }
    return rendered;
}
"""
    )


def _is_viazen_managed_router_file(row,expected_name):
    if not isinstance(row,dict) or row.get("name")!=expected_name:
        return False
    if row.get("source")!="local" or row.get("type")!="generic":
        return False
    disp=str(row.get("displayName") or "")
    if not disp.startswith("ViaZen ") or "系统托管" not in disp:
        return False
    procs=row.get("process")
    if not isinstance(procs,list):
        return False
    needles=("__VIAZEN_COL_SECRET__",) if expected_name==MIHOMO_ROUTER_FILE else ("ViaZen","const SPEC = ")
    return any(
        isinstance(op,dict)
        and op.get("type")=="Script Operator"
        and isinstance((op.get("args") or {}).get("content"),str)
        and any(n in (op.get("args") or {}).get("content","") for n in needles)
        for op in procs
    )


def _assert_router_file_managed_or_absent(existing_map,rf_name):
    if rf_name in existing_map and not _is_viazen_managed_router_file(existing_map[rf_name],rf_name):
        raise Stop(f"检测到与 ViaZen 托管路由同名的用户自定义 Sub-Store 文件（{rf_name}），已保留原内容并停止覆盖，请先重命名或移出该文件。")


def _restore_router_files(api,originals):
    if not originals:
        return
    live_list=api.call("/api/files")
    if not isinstance(live_list,list):
        raise Stop("回滚阶段无法读取 Sub-Store 文件清单。")
    live_map={r.get("name"):r for r in live_list if isinstance(r,dict) and r.get("name")}
    for rf_name,rf_row in originals.items():
        if rf_row is None:
            if rf_name in live_map:
                if not _is_viazen_managed_router_file(live_map[rf_name],rf_name):
                    raise Stop(f"回滚拒绝删除非 ViaZen 托管的同名文件（{rf_name}）。")
                api.call("/api/file/"+urllib.parse.quote(rf_name,safe=""),method="DELETE")
        else:
            if rf_name in live_map:
                api.call("/api/file/"+urllib.parse.quote(rf_name,safe=""),method="PATCH",data=rf_row)
            else:
                api.call("/api/files",method="POST",data=rf_row)
    after_list=api.call("/api/files")
    if not isinstance(after_list,list):
        raise Stop("回滚后无法回读 Sub-Store 文件清单。")
    after_map={r.get("name"):r for r in after_list if isinstance(r,dict) and r.get("name")}
    for rf_name,rf_row in originals.items():
        if rf_row is None:
            if rf_name in after_map:
                raise Stop(f"Sub-Store 路由文件 {rf_name} 回滚后仍未清理。")
        else:
            actual=after_map.get(rf_name)
            keys=("displayName","source","type","content","process")
            if not isinstance(actual,dict) or any(actual.get(k)!=rf_row.get(k) for k in keys):
                raise Stop(f"Sub-Store 路由文件 {rf_name} 回滚后回读校验不一致。")


def ensure_mihomo_router_file(api,*,strict=False):
    """Create or update the single system-managed Sub-Store File for live dynamic Mihomo Provider output."""
    payload={
        "name":MIHOMO_ROUTER_FILE,
        "displayName":"ViaZen Mihomo 动态地区分流模板（系统托管）",
        "source":"local",
        "content":"{}",
        "type":"generic",
        "process":[{"type":"Script Operator","args":{"mode":"script","content":build_mihomo_router_script()},"disabled":False}],
    }
    try:
        existing=api.call("/api/files")
    except (Stop,OSError,ValueError,TypeError,AttributeError,http.client.HTTPException) as exc:
        if strict:
            raise Stop(f"读取 Sub-Store 文件列表失败，无法写入 {MIHOMO_ROUTER_FILE}：{exc}") from exc
        return False
    if not isinstance(existing,list):
        if strict:
            raise Stop(f"Sub-Store 文件列表返回格式异常，无法写入 {MIHOMO_ROUTER_FILE}。")
        return False
    existing_map={row.get("name"):row for row in existing if isinstance(row,dict) and row.get("name")}
    _assert_router_file_managed_or_absent(existing_map,MIHOMO_ROUTER_FILE)
    if MIHOMO_ROUTER_FILE in existing_map:
        api.call("/api/file/"+MIHOMO_ROUTER_FILE,"PATCH",payload)
    else:
        api.call("/api/files","POST",payload)
    return True


def build_shadowrocket_conf(domain):
    """Build universal Shadowrocket .conf routing profile aligned with ViaZen routing model."""
    lines=[
        "# ViaZen V2.0.2 Universal Shadowrocket Routing Config",
        "[General]",
        "bypass-system = true",
        "skip-proxy = 192.168.0.0/16, 10.0.0.0/8, 172.16.0.0/12, 127.0.0.0/8, 169.254.0.0/16, localhost, *.local, ::1/128, fc00::/7, fe80::/10",
        "tun-excluded-routes = 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16",
        "dns-server = system",
        "ipv6 = true",
        "prefer-ipv6 = false",
        "icmp-auto-reply = true",
        "always-reject-url-rewrite = false",
        "private-ip-answer = true",
        "",
        "[Rule]",
        "# Private / LAN / Subscription self-domain",
        "DOMAIN-SUFFIX,lan,DIRECT",
        "DOMAIN-SUFFIX,local,DIRECT",
        "IP-CIDR,10.0.0.0/8,DIRECT,no-resolve",
        "IP-CIDR,172.16.0.0/12,DIRECT,no-resolve",
        "IP-CIDR,192.168.0.0/16,DIRECT,no-resolve",
        "IP-CIDR,127.0.0.0/8,DIRECT,no-resolve",
        "IP-CIDR,169.254.0.0/16,DIRECT,no-resolve",
        "IP-CIDR6,::1/128,DIRECT,no-resolve",
        "IP-CIDR6,fc00::/7,DIRECT,no-resolve",
        "IP-CIDR6,fe80::/10,DIRECT,no-resolve",
    ]
    if domain and not ip_identity(domain):
        lines.append(f"DOMAIN,{domain},DIRECT")
    lines.append("# Steam CDN download direct")
    for dom in ROUTING_STEAM_DL_DOMAINS:
        lines.append(f"DOMAIN-SUFFIX,{dom},DIRECT")
    lines.append("# AI services: block UDP/443 QUIC first, then route via PROXY")
    for ai_name,doms,_ in ROUTING_AI_GROUPS:
        lines.append(f"# {ai_name}")
        for dom in doms:
            lines.append(f"AND,((PROTOCOL,UDP),(DEST-PORT,443),(DOMAIN-SUFFIX,{dom})),REJECT")
        for dom in doms:
            lines.append(f"DOMAIN-SUFFIX,{dom},PROXY")
    lines.append("# TikTok, Overseas Social & X")
    for dom in (*ROUTING_TIKTOK_DOMAINS,*(d for _,doms,_ in ROUTING_SOCIAL_GROUPS for d in doms),*ROUTING_X_DOMAINS):
        lines.append(f"DOMAIN-SUFFIX,{dom},PROXY")
    lines.extend([
        "# Major international services via PROXY",
        "DOMAIN-SUFFIX,youtube.com,PROXY",
        "DOMAIN-SUFFIX,googlevideo.com,PROXY",
        "DOMAIN-SUFFIX,ytimg.com,PROXY",
        "DOMAIN-SUFFIX,youtu.be,PROXY",
        "DOMAIN-SUFFIX,netflix.com,PROXY",
        "DOMAIN-SUFFIX,nflxvideo.net,PROXY",
        "DOMAIN-SUFFIX,disneyplus.com,PROXY",
        "DOMAIN-SUFFIX,bamgrid.com,PROXY",
        "DOMAIN-SUFFIX,t.me,PROXY",
        "DOMAIN-SUFFIX,telegram.org,PROXY",
        "DOMAIN-SUFFIX,github.com,PROXY",
        "DOMAIN-SUFFIX,githubusercontent.com,PROXY",
        "DOMAIN-SUFFIX,google.com,PROXY",
        "DOMAIN-SUFFIX,googleapis.com,PROXY",
        "DOMAIN-SUFFIX,gstatic.com,PROXY",
        "DOMAIN-SUFFIX,steamcommunity.com,PROXY",
        "DOMAIN-SUFFIX,steampowered.com,PROXY",
        "IP-CIDR,91.108.4.0/22,PROXY,no-resolve",
        "IP-CIDR,91.108.8.0/21,PROXY,no-resolve",
        "IP-CIDR,91.108.16.0/22,PROXY,no-resolve",
        "IP-CIDR,91.108.56.0/22,PROXY,no-resolve",
        "IP-CIDR,149.154.160.0/20,PROXY,no-resolve",
        "# Domestic CN direct & catch-all",
        "DOMAIN-SUFFIX,cn,DIRECT",
        "GEOIP,CN,DIRECT",
        "FINAL,PROXY",
    ])
    return "\n".join(lines)+"\n"


def build_singbox_router_script():
    """Return Sub-Store File Script Operator that renders live sing-box 1.12+/1.14+ routed JSON."""
    spec={
        "ruleSets":[{"tag":n,"srs":f"https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo/{SINGBOX_RULE_SET_SRS[n]}"}
                    for n,_,_ in ROUTING_RULE_SETS if n in SINGBOX_RULE_SET_SRS],
        "steamDl":list(ROUTING_STEAM_DL_DOMAINS),
        "aiGroups":[{"name":n,"domains":list(d),"rs":rs} for n,d,rs in ROUTING_AI_GROUPS],
        "googleAuthQuic":list(ROUTING_GOOGLE_AUTH_QUIC_DOMAINS),
        "tiktok":list(ROUTING_TIKTOK_DOMAINS),
        "socialGroups":[{"name":n,"domains":list(d),"rs":rs} for n,d,rs in ROUTING_SOCIAL_GROUPS],
        "xDomains":list(ROUTING_X_DOMAINS),
        "youtubeFallback":list(ROUTING_YOUTUBE_FALLBACK_DOMAINS),
        "googleFcm":list(ROUTING_GOOGLE_FCM_DOMAINS),
        "googleFallback":list(ROUTING_GOOGLE_FALLBACK_DOMAINS),
        "onedrive":list(ROUTING_ONEDRIVE_DOMAINS),
        "infoExclude":ROUTING_INFO_EXCLUDE.replace("(?i)",""),
        "regions":[{"name":n,"pattern":p.replace("(?i)",""),
                    "exclude":(routing_region_exclude_pattern(n) or "").replace("(?i)",""),
                    "ai":a} for n,p,a in ROUTING_REGIONS],
    }
    return (
        "const SPEC = " + json.dumps(spec,ensure_ascii=False) + ";\n"
        """async function operator(input) {
    const opts = (input && input.$options) || (typeof $options !== 'undefined' && $options) || {};
    const col = String(opts.col || '').trim();
    const selfDomain = String(opts.self || '').trim();
    if (!col) throw new Error('missing collection parameter');
    const raw = await produceArtifact({ type: 'collection', name: col, platform: 'sing-box', noFlow: true });
    const parsed = typeof raw === 'string' ? JSON.parse(raw) : raw;
    const infoRe = SPEC.infoExclude ? new RegExp(SPEC.infoExclude, 'i') : null;
    const nodes = (Array.isArray(parsed) ? parsed : (parsed && parsed.outbounds) || [])
        .filter(n => n && typeof n === 'object' && n.tag && n.type && !['direct','block','dns','selector','urltest'].includes(n.type) && !(infoRe && infoRe.test(n.tag)));
    if (!nodes.length) throw new Error('no valid sing-box outbounds');
    const allTags = nodes.map(n => n.tag);
    const uniq = arr => [...new Set(arr.filter(Boolean))];

    const regionGroups = [];
    const activeRegions = [];
    const activeAiRegions = [];
    const matched = new Set();
    for (const r of SPEC.regions) {
        const re = new RegExp(r.pattern, 'i');
        const excl = r.exclude ? new RegExp(r.exclude, 'i') : null;
        const hits = allTags.filter(t => re.test(t) && !(excl && excl.test(t)));
        if (hits.length) {
            hits.forEach(t => matched.add(t));
            regionGroups.push({ type: 'urltest', tag: r.name, outbounds: hits, url: 'https://www.gstatic.com/generate_204', interval: '5m', tolerance: 50 });
            activeRegions.push(r.name);
            if (r.ai) activeAiRegions.push(r.name);
        }
    }
    const others = allTags.filter(t => !matched.has(t));
    if (others.length) {
        regionGroups.push({ type: 'urltest', tag: '🌍 其他地区', outbounds: others, url: 'https://www.gstatic.com/generate_204', interval: '5m', tolerance: 50 });
        activeRegions.push('🌍 其他地区');
        activeAiRegions.push('🌍 其他地区');
    }

    const outbounds = [
        { type: 'selector', tag: '默认出口', outbounds: uniq(['⚡ 自动测速', ...activeRegions, '🎯 手动选择', 'DIRECT', ...allTags]), default: '⚡ 自动测速' },
        { type: 'selector', tag: 'AI出口', outbounds: uniq(['默认出口', '🎯 手动选择', '⚡ 自动测速', ...activeAiRegions, ...allTags]), default: '默认出口' },
    ];
    for (const ai of SPEC.aiGroups) {
        const head = ai.name === 'Gemini'
            ? ['Google', 'AI出口', '默认出口', '🎯 手动选择', '⚡ 自动测速', ...activeAiRegions, 'DIRECT', ...allTags]
            : ['AI出口', '默认出口', '🎯 手动选择', '⚡ 自动测速', ...activeAiRegions, 'DIRECT', ...allTags];
        outbounds.push({ type: 'selector', tag: ai.name, outbounds: uniq(head), default: ai.name === 'Gemini' ? 'Google' : 'AI出口' });
    }
    for (const svc of ['TikTok','Instagram','Facebook','WhatsApp','LINE','Telegram','X','YouTube','Netflix','Disney+']) {
        outbounds.push({ type: 'selector', tag: svc, outbounds: uniq(['默认出口', '⚡ 自动测速', ...activeRegions, '🎯 手动选择', 'DIRECT', ...allTags]), default: '默认出口' });
    }
    outbounds.push(
        { type: 'selector', tag: 'Google', outbounds: uniq(['AI出口', '默认出口', '⚡ 自动测速', ...activeRegions, '🎯 手动选择', 'DIRECT', ...allTags]), default: 'AI出口' },
        { type: 'selector', tag: 'Google FCM', outbounds: uniq(['Google', '默认出口', '⚡ 自动测速', ...activeRegions, '🎯 手动选择', 'DIRECT', ...allTags]), default: 'Google' },
        { type: 'selector', tag: 'Microsoft', outbounds: uniq(['默认出口', '⚡ 自动测速', ...activeRegions, '🎯 手动选择', 'DIRECT', ...allTags]), default: '默认出口' },
        { type: 'selector', tag: 'OneDrive', outbounds: uniq(['Microsoft', '默认出口', '⚡ 自动测速', ...activeRegions, '🎯 手动选择', 'DIRECT', ...allTags]), default: 'Microsoft' },
    );
    for (const svc of ['Apple','GitHub','Steam社区']) {
        outbounds.push({ type: 'selector', tag: svc, outbounds: uniq(['默认出口', '⚡ 自动测速', ...activeRegions, '🎯 手动选择', 'DIRECT', ...allTags]), default: '默认出口' });
    }
    outbounds.push(
        { type: 'selector', tag: 'Steam下载', outbounds: ['DIRECT', '默认出口', '⚡ 自动测速', '🎯 手动选择'], default: 'DIRECT' },
        ...regionGroups,
        { type: 'urltest', tag: '⚡ 自动测速', outbounds: allTags, url: 'https://www.gstatic.com/generate_204', interval: '5m', tolerance: 50 },
        { type: 'selector', tag: '🎯 手动选择', outbounds: allTags },
        { type: 'selector', tag: '国内网站', outbounds: ['DIRECT', '默认出口', '⚡ 自动测速', '🎯 手动选择'], default: 'DIRECT' },
        { type: 'selector', tag: '漏网流量', outbounds: ['默认出口', 'DIRECT', '⚡ 自动测速', '🎯 手动选择'], default: '默认出口' },
        { type: 'direct', tag: 'DIRECT' },
        ...nodes,
    );

    const isIp = s => /^[0-9.]+$/.test(s) || s.includes(':');
    const dnsRules = [{ rule_set: ['private'], server: 'dns-local' }];
    if (selfDomain && !isIp(selfDomain)) dnsRules.push({ domain: [selfDomain], server: 'dns-direct' });
    dnsRules.push({ domain_suffix: ['google.cn', 'googleapis.cn'], server: 'dns-remote' });
    dnsRules.push({ rule_set: ['cn'], server: 'dns-direct' });

    const allAiDomains = [...SPEC.googleAuthQuic, ...SPEC.aiGroups.flatMap(g => g.domains)];
    const allAiRuleSets = SPEC.aiGroups.map(g => g.rs).filter(Boolean);
    const routeRules = [
        { action: 'sniff' },
        { protocol: 'dns', action: 'hijack-dns' },
        { ip_is_private: true, outbound: 'DIRECT' },
        { rule_set: ['private'], outbound: 'DIRECT' },
    ];
    if (selfDomain && !isIp(selfDomain)) routeRules.push({ domain: [selfDomain], outbound: 'DIRECT' });
    routeRules.push(
        { domain_suffix: SPEC.steamDl, outbound: 'Steam下载' },
        { protocol: 'quic', domain_suffix: allAiDomains, action: 'reject' },
        { protocol: 'quic', rule_set: allAiRuleSets, action: 'reject' },
    );
    for (const ai of SPEC.aiGroups) {
        routeRules.push({ domain_suffix: ai.domains, outbound: ai.name });
        if (ai.rs) routeRules.push({ rule_set: [ai.rs], outbound: ai.name });
    }
    routeRules.push(
        { domain_suffix: SPEC.tiktok, outbound: 'TikTok' },
        { rule_set: ['tiktok'], outbound: 'TikTok' },
    );
    for (const soc of SPEC.socialGroups) {
        routeRules.push({ domain_suffix: soc.domains, outbound: soc.name });
        if (soc.rs) routeRules.push({ rule_set: [soc.rs], outbound: soc.name });
    }
    routeRules.push(
        { domain_suffix: SPEC.xDomains, outbound: 'X' },
        { rule_set: ['twitter'], outbound: 'X' },
        { domain_suffix: SPEC.youtubeFallback, outbound: 'YouTube' },
        { rule_set: ['youtube'], outbound: 'YouTube' },
        { rule_set: ['netflix'], outbound: 'Netflix' },
        { rule_set: ['disney'], outbound: 'Disney+' },
        { rule_set: ['telegram'], outbound: 'Telegram' },
        { domain_suffix: SPEC.googleFcm, outbound: 'Google FCM' },
        { rule_set: ['googlefcm'], outbound: 'Google FCM' },
        { domain_suffix: SPEC.googleFallback, outbound: 'Google' },
        { rule_set: ['google'], outbound: 'Google' },
        { domain_suffix: SPEC.onedrive, outbound: 'OneDrive' },
        { rule_set: ['onedrive'], outbound: 'OneDrive' },
        { rule_set: ['microsoft'], outbound: 'Microsoft' },
        { rule_set: ['apple'], outbound: 'Apple' },
        { rule_set: ['github'], outbound: 'GitHub' },
        { rule_set: ['steam'], outbound: 'Steam社区' },
        { rule_set: ['cn'], outbound: '国内网站' },
        { rule_set: ['telegram-ip'], outbound: 'Telegram' },
        { rule_set: ['google-ip'], outbound: 'Google' },
        { rule_set: ['netflix-ip'], outbound: 'Netflix' },
        { rule_set: ['cn-ip'], outbound: '国内网站' },
    );

    const doc = {
        log: { level: 'info', timestamp: true },
        dns: {
            servers: [
                { type: 'https', tag: 'dns-remote', server: '1.1.1.1', detour: '默认出口' },
                { type: 'udp', tag: 'dns-direct', server: '223.5.5.5' },
                { type: 'local', tag: 'dns-local' },
            ],
            rules: dnsRules,
            final: 'dns-remote',
        },
        inbounds: [{ type: 'mixed', listen: '127.0.0.1', listen_port: 2080 }],
        outbounds,
        route: {
            default_domain_resolver: 'dns-direct',
            auto_detect_interface: true,
            rule_set: SPEC.ruleSets.map(rs => ({
                type: 'remote',
                tag: rs.tag,
                format: 'binary',
                url: rs.srs,
                download_detour: '默认出口',
                update_interval: '1d',
            })),
            rules: routeRules,
            final: '漏网流量',
        },
    };
    const rendered = JSON.stringify(doc, null, 2);
    if (input && typeof input === 'object' && '$content' in input) {
        input.$content = rendered;
        return input;
    }
    return rendered;
}
"""
    )


def ensure_singbox_router_file(api,*,strict=False):
    """Create or update the single system-managed Sub-Store File for live routed sing-box output."""
    payload={
        "name":SINGBOX_ROUTER_FILE,
        "displayName":"ViaZen sing-box 通用分流模板（系统托管）",
        "source":"local",
        "content":"{}",
        "type":"generic",
        "process":[{"type":"Script Operator","args":{"mode":"script","content":build_singbox_router_script()},"disabled":False}],
    }
    try:
        existing=api.call("/api/files")
    except (Stop,OSError,ValueError,TypeError,AttributeError,http.client.HTTPException) as exc:
        if strict:
            raise Stop(f"读取 Sub-Store 文件列表失败，无法写入 {SINGBOX_ROUTER_FILE}：{exc}") from exc
        return False
    if not isinstance(existing,list):
        if strict:
            raise Stop(f"Sub-Store 文件列表返回格式异常，无法写入 {SINGBOX_ROUTER_FILE}。")
        return False
    existing_map={row.get("name"):row for row in existing if isinstance(row,dict) and row.get("name")}
    _assert_router_file_managed_or_absent(existing_map,SINGBOX_ROUTER_FILE)
    if SINGBOX_ROUTER_FILE in existing_map:
        api.call("/api/file/"+SINGBOX_ROUTER_FILE,"PATCH",payload)
    else:
        api.call("/api/files","POST",payload)
    return True


def aggregate_profiles_dir():
    return AGGREGATE_PROFILES if BASE==Path("/etc/viazen") else (BASE/"aggregate-profiles")


def write_aggregate_profile(path,text):
    """Write a read-only aggregate profile readable by root and www-data only (0750/0640)."""
    pdir=path.parent
    pdir.mkdir(mode=0o750,parents=True,exist_ok=True)
    atomic(path,text,0o640)
    try:
        gid=pwd.getpwnam("www-data").pw_gid
        os.chown(pdir,0,gid)
        os.chmod(pdir,0o750)
        os.chown(path,0,gid)
        os.chmod(path,0o640)
    except (KeyError,PermissionError,OSError):
        pass


def share_mihomo_variant_path():
    return SUBDATA / "mihomo-variant.txt"


def sync_share_mihomo_variant(variant):
    v = normalize_mihomo_variant(variant, "standard")
    p = share_mihomo_variant_path()
    if p.parent.is_dir():
        atomic(p, v + "\n", 0o644)
    return v


def _parse_clashmeta_proxies_yaml(yaml_text):
    if isinstance(yaml_text, bytes):
        yaml_text = yaml_text.decode("utf-8", "replace")
    if not isinstance(yaml_text, str) or not yaml_text.strip():
        return []
    proxies = []
    for line in yaml_text.splitlines():
        s = line.strip()
        if s.startswith("- {") and s.endswith("}"):
            try:
                obj = json.loads(s[2:].strip())
                if isinstance(obj, dict):
                    proxies.append(obj)
                    continue
            except ValueError:
                pass
    if proxies:
        return proxies
    try:
        import yaml  # optional on host if PyYAML is installed
        doc = yaml.safe_load(yaml_text)
        if isinstance(doc, dict) and isinstance(doc.get("proxies"), list):
            return [p for p in doc["proxies"] if isinstance(p, dict)]
    except Exception:
        pass
    return []


def aggregate_download_metadata(collection, suffix=""):
    """Use the exact profile label on full Mihomo URLs; file extension on raw export URLs."""
    if not SUB_SLUG.fullmatch(collection) or suffix not in ("", ".yaml", ".json", ".txt", ".conf"):
        raise Stop("聚合下载元数据格式无效。")
    filename=collection if not suffix or collection.lower().endswith(suffix) else collection+suffix
    return (f'add_header Profile-Title "{collection}"; '
            f"""add_header Content-Disposition 'inline; filename="{filename}"';""")


def substore_publish(state,api,*,plan=None,dns_token="",recovery=None,batch=None,mihomo_variant=None):
    if not state.get("owned") or not active("viazen-substore-guard.service"):
        raise Stop("仅能发布本机低权限且出口保护正常的独立聚合实例。")
    nginx=ensure_nginx() if (plan or batch) else shutil.which("nginx")
    if not nginx:
        raise Stop("需要受管理员维护的 nginx。不会替换、重启或重配其他 nginx 服务。")
    capabilities=operation([nginx,"-V"])
    can_profile=b"--with-http_sub_module" in capabilities.stderr+capabilities.stdout
    operation(["nft","list","table","inet","viazen_substore"],name="复查聚合服务出口保护")
    formats={"uri":"URI","uri-base64":"V2Ray","mihomo-provider":"ClashMeta","substore-json":"JSON"}
    before=state.get("publication")
    optional={"sing-box-outbounds":"sing-box","shadowrocket":"Shadowrocket","stash":"Stash","surge":"Surge","loon":"Loon","quantumult-x":"QX"}
    publication=before or (recovery[0] if recovery else None)
    if mihomo_variant in ("standard", "chain"):
        active_variant = mihomo_variant
    elif before is not None:
        active_variant = normalize_mihomo_variant(before.get("mihomo_variant") or state.get("mihomo_variant"), "standard")
    elif plan and plan.get("mihomo_variant"):
        active_variant = normalize_mihomo_variant(plan.get("mihomo_variant"), "chain")
    elif recovery:
        active_variant = normalize_mihomo_variant((recovery[0] or {}).get("mihomo_variant") or state.get("mihomo_variant"), "standard")
    elif plan:
        active_variant = "chain"
    else:
        v_choice = menu_choice("默认 Mihomo 分流版本（/mihomo 与官方分享默认；/mihomo-standard 与 /mihomo-chain 均同步开放）：1 Chain 链式增强版（推荐）；2 Standard 标准分流版", range(1, 3), 1)
        active_variant = "chain" if v_choice == "1" else "standard"
    records=dict(publication.get("collections",{publication.get("collection"): {"secret":publication.get("secret"),"enabled": True}})) if publication else {}
    col_node_names={}
    col_clash_proxies={}
    def probe_collection_formats(col_name):
        api.call("/api/collection/"+col_name)
        for target in formats.values():
            data=api.call(f"/download/collection/{col_name}/{target}?noFlow=true",raw=True)
            if not data.strip():
                raise Stop("上游集合存在空输出，无法生成私密链接。")
            if target=="ClashMeta":
                if not re.search(br'(?m)^proxies:\s*\n\s*-',data):
                    raise Stop("官方节点列表不符合 Provider 容器格式。")
                parsed_cm = _parse_clashmeta_proxies_yaml(data)
                if parsed_cm:
                    col_clash_proxies[col_name] = parsed_cm
            if target=="JSON":
                try:
                    parsed_nodes=json.loads(data)
                    if isinstance(parsed_nodes,list):
                        col_node_names[col_name]=[str(n.get("name","")).strip() for n in parsed_nodes if isinstance(n,dict) and str(n.get("name","")).strip()]
                except (ValueError,TypeError,AttributeError):
                    pass
        found=[]
        for label,target in optional.items():
            try:
                data=api.call(f"/download/collection/{col_name}/{target}?noFlow=true",raw=True).strip()
                if target=="sing-box":
                    usable=any(n.get("server") and n.get("server_port") for n in json.loads(data).get("outbounds",[]))
                elif target=="Stash" or target=="Shadowrocket" and data.startswith(b"proxies:"):
                    usable=bool(re.search(br'(?m)^proxies:\s*\n\s*-',data))
                else:
                    usable=bool(data and not data.lower().startswith((b"<",b"{",b"error")) and (b"://" in data or b"=" in data or target=="Shadowrocket" and b"://" in base64.b64decode(data,validate=True)))
                if usable:
                    found.append(label)
                    if target=="sing-box" and can_profile and data.startswith(b'{\n  "outbounds":'):
                        found.append("sing-box")
            except (Stop,ValueError,TypeError,AttributeError):
                continue
        return found

    if batch is not None:
        if not before:
            raise Stop("联合聚合发布需要本机已开启正式 HTTPS 聚合。")
        action="1"
        old_secret=None
        for rm_name in batch.get("remove") or ():
            records.pop(rm_name,None)
        for park_name in batch.get("park") or ():
            if park_name in records:
                records[park_name]={**records[park_name],"enabled":False}
        pub_names=list(batch.get("publish") or ())
        if not pub_names:
            raise Stop("联合聚合缺少可发布的有效集合。")
        for col_name in pub_names:
            if not SUB_SLUG.fullmatch(col_name):
                raise Stop("集合标识不合规。")
            prior=records.get(col_name,{})
            col_secret=prior.get("secret") or secrets.token_urlsafe(34)
            records[col_name]={**prior,"secret":col_secret,"enabled":True,"formats":probe_collection_formats(col_name)}
        name=pub_names[0]
        secret=records[name]["secret"]
    else:
        name=plan["collection"] if plan else ask("要发布的已验证集合")
        if not SUB_SLUG.fullmatch(name):
            raise Stop("集合标识不合规。")
        action="1"
        if not plan and name in records:
            action=ask("1 发布或保留链接；2 独立轮换；3 停用下载；4 删除发布（保留上游集合）",1)
        if action not in ("1","2","3","4"):
            raise Stop("未知集合操作。")
        available=probe_collection_formats(name) if action in ("1","2") else []
        prior=records.get(name,{})
        old_secret=prior.get("secret")
        secret=old_secret if old_secret and action!="2" else secrets.token_urlsafe(34)
        if action=="4":
            records.pop(name)
        else:
            records[name]={**prior,"secret":secret,"enabled":action!="3","formats":available if action in ("1","2") else prior.get("formats",[])}
    location=BASE/"aggregate"
    conf=location/"nginx.conf"
    cert,key=location/"fullchain.pem",location/"privkey.pem"
    if before:
        domain,exposed=before["domain"],before["port"]
        addresses=tuple(before.get("origin_addresses",[before.get("origin_address","")]))
        if plan and (domain!=plan["host"] or exposed!=plan["port"] or before.get("origin_nets")
                     or addresses!=selected_addresses(plan)):
            raise Stop("现有聚合发布与已授权的部署计划不同，保留原发布。")
        blob=check_tls(cert,key,domain)
        certificate_source=before.get("certificate_source","import")
        nets=before.get("origin_nets",{})
        zone=before.get("zone","")
        ip=before.get("origin_address","")
        if nets and action in ("1","2"):
            if not zone or not ip:
                raise Stop("既有橙云发布缺少来源授权信息，请核对后再发布。")
            nets,edges=check_subscription_edge(domain,ip,zone,exposed)
    elif plan:
        domain,exposed,ip=plan["host"],plan["port"],plan["address"]
        addresses=selected_addresses(plan)
        nets={}
        zone=""
        protect_domain(domain)
        if ip_identity(domain):
            if domain!=ip:
                raise Stop("聚合 IP 与部署计划不一致。")
        else:
            verify_direct_dns(domain,addresses,wait=True)
        if exposed in used_ports():
            raise Stop("预留的正式聚合端口已占用。")
        blob,certificate_source=(recovery[1] if recovery else
            certificate_material([domain],"aggregate",email_hint=plan["email"],
                                 dns_token=dns_token,automatic=True,ipv6=ipv6_enabled(plan)))
    else:
        host_state=current() if STATE.exists() else {}
        default_addrs=selected_addresses(host_state) if host_state.get("address") else ()
        value=ask("聚合域名或本机已授权的公网 IP（支持 IPv4 / IPv6）")
        domain=valid_ip(value) if ip_identity(value) else host(value)
        protect_domain(domain)
        if ip_identity(domain):
            ip=domain
            addresses=(domain,)
            orange=False
        else:
            if default_addrs and confirm(f"沿用当前部署的公网地址（{'、'.join(default_addrs)}）"):
                addresses=default_addrs
                ip=addresses[0]
            else:
                addr_plan=plan_addresses(zone="manual")
                addresses=selected_addresses(addr_plan)
                ip=addresses[0]
            orange=ipv4_enabled({"address":ip}) and confirm("聚合下载使用橙云并限制官方回源地址（默认灰云）")
        if orange:
            addresses=(ip,)
        exposed=port(ask("独立 HTTPS 聚合端口",2087 if orange else 24496))
        nets={}
        zone=""
        if orange:
            zone=host(ask("该聚合子域名所属的授权 DNS 区域"))
            protect_domain(zone)
            if not domain.endswith("."+zone):
                raise Stop("聚合入口须为该区域的独立子域名。")
            nets,edges=check_subscription_edge(domain,ip,zone,exposed)
        elif ip_identity(domain):
            if ip_identity(domain).version==6 and domain not in public_ipv6_candidates():
                raise Stop("所选聚合 IPv6 未在本机就绪。")
        else:
            verify_direct_dns(domain,addresses)
        if exposed in used_ports():
            raise Stop("端口已占用。")
        blob,certificate_source=certificate_material([domain],"aggregate",edge=orange,
                                                     ipv6=any(":" in a for a in addresses))
    if STATE.exists() and (policy:=current().get("strict_firewall")) and exposed not in policy["extra_tcp"]:
        raise Stop("当前默认拒绝策略尚未显式开放此聚合端口。")
    if not plan and batch is None and not confirm("只开放集合下载的固定路径和端口"):
        return
    location.mkdir(mode=0o700,exist_ok=True)
    originals={f:(f.read_bytes(),f.stat().st_mode&0o777) for f in (conf,cert,key) if f.is_file()}
    origin_geo=""
    origin_acl=""
    if nets:
        origin_geo="geo $viazen_origin { default 0; 127.0.0.1 1;\n"+"\n".join(f"{ipaddress.ip_network(cidr)} 1;" for cidr in nets["net4"]+nets["net6"])+"\n}"
        origin_acl="if ($viazen_origin = 0) { return 403; }"
    try:
        raw_files=api.call("/api/files")
    except (Stop,OSError,ValueError,TypeError,http.client.HTTPException) as exc:
        raise Stop(f"发布前无法获取 Sub-Store 文件清单，已停止修改：{exc}") from exc
    if not isinstance(raw_files,list):
        raise Stop("发布前 Sub-Store 文件清单格式异常，已停止修改。")
    existing_files={row.get("name"):row for row in raw_files if isinstance(row,dict) and row.get("name")}
    router_file_originals={rf_name:existing_files.get(rf_name) for rf_name in (SINGBOX_ROUTER_FILE,MIHOMO_ROUTER_FILE)}
    for rf_name in (SINGBOX_ROUTER_FILE,MIHOMO_ROUTER_FILE):
        _assert_router_file_managed_or_absent(existing_files,rf_name)
    if not before and (UNITS/"viazen-aggregate.service").exists():
        raise Stop("发现未识别的聚合 HTTPS 服务，已停止。")
    registry=snapshot_acme_registry()
    was_running=bool(before) and active("viazen-aggregate.service")
    profile_originals={}
    profile_writes=[]
    variant_path=share_mihomo_variant_path()
    variant_orig=(variant_path.read_bytes(),variant_path.stat().st_mode&0o777) if variant_path.is_file() and not variant_path.is_symlink() else None
    try:
        sb_router_ready=ensure_singbox_router_file(api,strict=True)
        mh_router_ready=can_profile and ensure_mihomo_router_file(api,strict=True)
        guard=[]
        published_secrets=set()
        for collection,record in records.items():
            if not record["enabled"]:
                continue
            if not SUB_SLUG.fullmatch(collection):
                raise Stop("已保存的发布集合名称格式无效。")
            collection_secret=record.get("secret","")
            if (not isinstance(collection_secret,str) or not re.fullmatch(r"[A-Za-z0-9_-]{32,96}",collection_secret)
                    or collection_secret in published_secrets):
                raise Stop("已保存的集合下载凭据格式不正确或与其他集合重复。")
            published_secrets.add(collection_secret)
            metadata=aggregate_download_metadata(collection)
            targets={**formats,**{key:optional[key] for key in record.get("formats",[]) if key in optional}}
            for label,target in targets.items():
                suffix=(".yaml" if target in ("ClashMeta","Clash","Stash") else
                        ".json" if target in ("JSON","sing-box") else
                        ".conf" if target in ("Surge","Loon","QX") else ".txt")
                raw_metadata=aggregate_download_metadata(collection,suffix)
                guard.append(f"""
        location = /{collection_secret}/{label} {{
          if ($request_uri != "/{collection_secret}/{label}") {{ return 404; }}
          if ($request_method !~ ^(GET|HEAD)$) {{ return 405; }}
          proxy_pass http://127.0.0.1:{state["port"]}/{state["prefix"]}/download/collection/{collection}/{target}?noFlow=true;
          proxy_hide_header Cache-Control;
          proxy_hide_header Profile-Title;
          proxy_hide_header Content-Disposition;
          proxy_hide_header Subscription-Userinfo;
          {raw_metadata}
          add_header Cache-Control "private, no-store" always;
          add_header Referrer-Policy "no-referrer" always;
        }}""")
            if "sing-box" in record.get("formats",[]):
                if sb_router_ready:
                    sb_opts=urllib.parse.quote(f"col={collection}&self={domain}",safe="")
                    guard.append(f"""location = /{collection_secret}/sing-box {{
          if ($request_uri != "/{collection_secret}/sing-box") {{ return 404; }}
          if ($request_method !~ ^(GET|HEAD)$) {{ return 405; }}
          proxy_pass http://127.0.0.1:{state["port"]}/{state["prefix"]}/api/file/{SINGBOX_ROUTER_FILE}?noCache=true&%24options={sb_opts};
          proxy_hide_header Content-Type;
          proxy_hide_header Cache-Control;
          proxy_hide_header Profile-Title;
          proxy_hide_header Content-Disposition;
          proxy_hide_header Subscription-Userinfo;
          add_header Content-Type "application/json; charset=utf-8" always;
          {aggregate_download_metadata(collection,".json")}
          add_header Cache-Control "private, no-store" always;
          add_header Referrer-Policy "no-referrer" always;
        }}""")
                else:
                    if not can_profile:
                        raise Stop("现有 sing-box 完整订阅依赖 Nginx http_sub_module；请先恢复该模块。")
                    guard.append(f"""location = /{collection_secret}/sing-box {{
          if ($request_uri != "/{collection_secret}/sing-box") {{ return 404; }}
          if ($request_method !~ ^(GET|HEAD)$) {{ return 405; }}
          proxy_set_header Accept-Encoding "";
          proxy_pass http://127.0.0.1:{state["port"]}/{state["prefix"]}/download/collection/{collection}/sing-box?noFlow=true;
          sub_filter_types *;
          sub_filter_once on;
          sub_filter '"outbounds":' '"inbounds":[{{"type":"mixed","listen":"127.0.0.1","listen_port":2080}}],"outbounds":';
          proxy_hide_header Cache-Control;
          proxy_hide_header Profile-Title;
          proxy_hide_header Content-Disposition;
          proxy_hide_header Subscription-Userinfo;
          {aggregate_download_metadata(collection,".json")}
          add_header Cache-Control "private, no-store" always;
          add_header Referrer-Policy "no-referrer" always;
        }}""")
            pdir=aggregate_profiles_dir()
            mihomo_file=pdir/f"{collection}-mihomo.yaml"
            mihomo_std_file=pdir/f"{collection}-mihomo-standard.yaml"
            mihomo_chn_file=pdir/f"{collection}-mihomo-chain.yaml"
            sr_file=pdir/f"{collection}-shadowrocket.conf"
            active_nodes=col_node_names.get(collection)
            if active_nodes is None:
                try:
                    raw_nodes=api.call(f"/download/collection/{collection}/JSON?noFlow=true",raw=True)
                    parsed_nodes=json.loads(raw_nodes)
                    if isinstance(parsed_nodes,list):
                        active_nodes=[str(n.get("name","")).strip() for n in parsed_nodes if isinstance(n,dict) and str(n.get("name","")).strip()]
                except (Stop,OSError,ValueError,TypeError,AttributeError):
                    active_nodes=None
            inline_proxies=col_clash_proxies.get(collection)
            if inline_proxies is None:
                try:
                    raw_cm=api.call(f"/download/collection/{collection}/ClashMeta?noFlow=true",raw=True)
                    inline_proxies=_parse_clashmeta_proxies_yaml(raw_cm)
                except (Stop,OSError,ValueError,TypeError,AttributeError):
                    inline_proxies=[]
            std_yaml=build_mihomo_profile_yaml(domain,exposed,collection,collection_secret,active_nodes=active_nodes,variant="standard")
            chn_yaml=build_mihomo_profile_yaml(domain,exposed,collection,collection_secret,active_nodes=active_nodes,variant="chain",inline_proxies=inline_proxies)
            default_yaml=chn_yaml if active_variant=="chain" else std_yaml
            profile_writes.append((mihomo_std_file,std_yaml))
            profile_writes.append((mihomo_chn_file,chn_yaml))
            profile_writes.append((mihomo_file,default_yaml))
            profile_writes.append((sr_file,build_shadowrocket_conf(domain)))
            for route_suffix,route_variant,static_file in (
                ("mihomo",active_variant,mihomo_file),
                ("mihomo-standard","standard",mihomo_std_file),
                ("mihomo-chain","chain",mihomo_chn_file),
            ):
                if mh_router_ready:
                    mh_opts=urllib.parse.quote(f"col={collection}&domain={domain}&port={exposed}&variant={route_variant}",safe="")
                    guard.append(f"""location = /{collection_secret}/{route_suffix} {{
          if ($request_uri != "/{collection_secret}/{route_suffix}") {{ return 404; }}
          if ($request_method !~ ^(GET|HEAD)$) {{ return 405; }}
          proxy_set_header Accept-Encoding "";
          proxy_pass http://127.0.0.1:{state["port"]}/{state["prefix"]}/api/file/{MIHOMO_ROUTER_FILE}?noCache=true&%24options={mh_opts};
          sub_filter_types *;
          sub_filter_once on;
          sub_filter '__VIAZEN_COL_SECRET__' '{collection_secret}';
          proxy_hide_header Content-Type;
          proxy_hide_header Cache-Control;
          proxy_hide_header Profile-Title;
          proxy_hide_header Content-Disposition;
          proxy_hide_header Subscription-Userinfo;
          add_header Content-Type "application/yaml; charset=utf-8" always;
          {metadata}
          add_header Cache-Control "private, no-store" always;
          add_header Referrer-Policy "no-referrer" always;
        }}""")
                else:
                    guard.append(f"""location = /{collection_secret}/{route_suffix} {{
          if ($request_uri != "/{collection_secret}/{route_suffix}") {{ return 404; }}
          if ($request_method !~ ^(GET|HEAD)$) {{ return 405; }}
          default_type "application/yaml; charset=utf-8";
          {metadata}
          add_header Cache-Control "private, no-store" always;
          add_header Referrer-Policy "no-referrer" always;
          alias {static_file};
        }}""")
            guard.append(f"""location = /{collection_secret}/shadowrocket-conf {{
          if ($request_uri != "/{collection_secret}/shadowrocket-conf") {{ return 404; }}
          if ($request_method !~ ^(GET|HEAD)$) {{ return 405; }}
          default_type "text/plain; charset=utf-8";
          {aggregate_download_metadata(collection,".conf")}
          add_header Cache-Control "private, no-store" always;
          add_header Referrer-Policy "no-referrer" always;
          alias {sr_file};
        }}""")
        fed_port=fed_nginx_port()
        fed_zone="limit_req_zone $binary_remote_addr zone=fed_ip:1m rate=5r/s;" if fed_port else ""
        fed_location=f"""
        location ~ ^/_viazen_fed/(join|sync|native)$ {{
          if ($request_method != POST) {{ return 405; }}
          limit_req zone=fed_ip burst=10 nodelay;
          client_max_body_size 256k;
          proxy_set_header Host $host;
          proxy_set_header X-Real-IP $remote_addr;
          proxy_pass http://127.0.0.1:{fed_port};
          add_header Cache-Control "private, no-store" always;
        }}""" if fed_port else ""
        listen=[f"listen {'127.0.0.1' if ip_identity(ip) and ':' in ip else '0.0.0.0'}:{exposed} ssl;"]
        listen.extend(f"listen [{valid_ip(address,6)}]:{exposed} ssl;" for address in addresses if ":" in address)
        generation=secrets.token_hex(12)
        nginx_config=f"""# ViaZen subscription-metadata-v1
    user www-data;
    pid /run/viazen-aggregate.pid;
    worker_shutdown_timeout 3s;
    error_log /dev/null crit;
    events {{ worker_connections 64; }}
    http {{
      access_log off;
      server_tokens off;
      proxy_buffering off;
      client_max_body_size 1k;
      {fed_zone}
      {origin_geo}
      server {{
        {" ".join(listen)}
        server_name {domain};
        {origin_acl}
        ssl_certificate {cert};
        ssl_certificate_key {key};
        ssl_protocols TLSv1.2 TLSv1.3;
        location / {{ add_header X-ViaZen-Generation {generation} always; return 404; }}
        {fed_location}
        {"".join(guard)}
      }}
    }}
    """
        profile_originals={p:p.read_bytes() for p,_ in profile_writes if p.is_file()}
        for p_path,p_text in profile_writes:
            write_aggregate_profile(p_path,p_text)
        sync_share_mihomo_variant(active_variant)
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
            if batch is not None and was_running and Path("/run/viazen-aggregate.pid").is_file():
                old_workers=[]
                try:
                    mpid=int(Path("/run/viazen-aggregate.pid").read_text().strip())
                    children_file=Path(f"/proc/{mpid}/task/{mpid}/children")
                    if children_file.is_file():
                        old_workers=[int(tok) for tok in children_file.read_text().split() if tok.isdigit()]
                except (OSError,ValueError):
                    old_workers=[]
                reloaded=operation([nginx,"-c",conf,"-s","reload"],check=False)
                if reloaded.returncode!=0:
                    operation(["systemctl","restart","viazen-aggregate.service"])
                elif old_workers:
                    drain_deadline=time.monotonic()+4.0
                    while time.monotonic()<drain_deadline and any(Path(f"/proc/{w}").exists() for w in old_workers):
                        time.sleep(.1)
            else:
                operation(["systemctl","restart","viazen-aggregate.service"])
        for _ in range(15):
            try:
                status,headers,_=_store_admin_raw_request(domain,exposed,"GET","/api/subs")
                if status==404 and headers.get("x-viazen-generation")==generation:
                    break
            except (OSError,http.client.HTTPException):
                pass
            time.sleep(.2)
        else:
            raise Stop("未通过本机 HTTPS 聚合身份验证。")
        if batch is not None:
            checks=[]
            for verify_col in pub_names:
                verify_sec=records[verify_col]["secret"]
                check_direct_subscription(f"https://{url_host(domain)}:{exposed}/{verify_sec}/uri",["127.0.0.1"])
                checks.extend([("/"+verify_sec+"/mihomo",200),("/"+verify_sec+"/mihomo-standard",200),
                               ("/"+verify_sec+"/mihomo-chain",200),("/"+verify_sec+"/uri?",404),
                               ("/"+verify_sec+"/uri?target=anything",404)])
                if "sing-box" in records[verify_col].get("formats",[]):
                    checks.append(("/"+verify_sec+"/sing-box",200))
        else:
            checks=[("/"+secret+"/uri",200 if action in ("1","2") else 404),
                    ("/"+secret+"/mihomo",200 if action in ("1","2") else 404),
                    ("/"+secret+"/mihomo-standard",200 if action in ("1","2") else 404),
                    ("/"+secret+"/mihomo-chain",200 if action in ("1","2") else 404),
                    ("/"+secret+"/uri?",404),("/"+secret+"/uri?target=anything",404),("/api/subs",404)]
            if action=="2" and old_secret:
                checks.append(("/"+old_secret+"/uri",404))
            if action in ("1","2") and "sing-box" in records[name].get("formats",[]):
                checks.append(("/"+secret+"/sing-box",200))
            if plan:
                checks.extend(("/"+secret+"/"+kind,200) for kind in ("uri-base64","mihomo","mihomo-standard","mihomo-chain","mihomo-provider","shadowrocket-conf","substore-json"))
        if fed_port:
            checks.append(("/_viazen_fed/sync",405))
        for route,status in checks:
            ctx=ssl.create_default_context()
            with ctx.wrap_socket(socket.create_connection(("127.0.0.1",exposed),timeout=15),server_hostname=domain) as sock:
                sock.sendall(f"GET {route} HTTP/1.1\r\nHost: {url_host(domain)}:{exposed}\r\nConnection: close\r\n\r\n".encode("ascii"))
                reply=http.client.HTTPResponse(sock)
                reply.begin()
                if reply.status!=status or (status==200 and "no-store" not in (reply.getheader("Cache-Control") or "")):
                    safe_route=route if route.startswith(("/api/","/_viazen_fed/")) else "/<secret>/"+route.split("/",2)[-1]
                    raise Stop(f"私密下载和管理路径隔离未通过（{safe_route} 期望 {status}，实得 {reply.status}）。")
                if plan and route.endswith(("/uri-base64","/mihomo-provider","/substore-json")):
                    public_body=reply.read(8*1024**2+1)
                    if len(public_body)>8*1024**2:
                        raise Stop("正式聚合输出超出检查上限。")
                    try:
                        if route.endswith("/uri-base64"):
                            # The fixed V2Ray exporter can leave an empty separator for an omitted protocol.
                            if b"://" in public_body or not check_uri_body(public_body,allow_empty_lines=True)[0]:
                                raise ValueError
                        elif route.endswith("/mihomo-provider"):
                            if not re.search(br'(?m)^proxies:\s*\n\s*-',public_body):
                                raise ValueError
                        else:
                            nodes=json.loads(public_body)
                            if not isinstance(nodes,list) or not nodes:
                                raise ValueError
                    except ValueError:
                        raise Stop("正式 HTTPS 聚合正文格式未通过。") from None
                elif route.endswith("/sing-box"):
                    try:
                        config=json.loads(reply.read(8*1024**2+1))
                        if not config.get("outbounds") or config.get("inbounds")!=[{"type":"mixed","listen":"127.0.0.1","listen_port":2080}]:
                            raise ValueError
                    except (AttributeError,ValueError):
                        raise Stop("实际 HTTPS 响应未返回完整 sing-box 配置。") from None
        if nets and action in ("1","2"):
            check_public_subscription(f"https://{domain}:{exposed}/{secret}/uri",edges)
        elif plan:
            check_direct_subscription(f"https://{url_host(domain)}:{exposed}/{secret}/uri",addresses)
        bind_certificate(certificate_source,cert,key,"viazen-aggregate.service",domain,exposed)
        published={"domain":domain,"port":exposed,"collections":records,"certificate_source":certificate_source,
                   "origin_nets":nets,"zone":zone,"origin_address":ip,"mihomo_variant":active_variant}
        if any(":" in address for address in addresses):
            published["origin_addresses"]=list(addresses)
        atomic(SUBSTATE,json.dumps({**state,"mihomo_variant":active_variant,"publication":published}))
        state["mihomo_variant"]=active_variant
        state["publication"]=published
    except (Stop,OSError,ValueError,TypeError,http.client.HTTPException,KeyboardInterrupt) as primary_exc:
        rb_errors=[]
        try:
            if variant_orig is not None:
                atomic(variant_path,*variant_orig)
            else:
                variant_path.unlink(missing_ok=True)
        except OSError as exc:
            rb_errors.append(f"默认分流版本标记恢复失败：{exc}")
        try:
            restore_acme_registry(registry)
        except (Stop,OSError,ValueError) as exc:
            rb_errors.append(f"ACME 登记恢复失败：{exc}")
        try:
            _restore_router_files(api,router_file_originals)
        except (Stop,OSError,ValueError,TypeError,http.client.HTTPException) as exc:
            rb_errors.append(f"Sub-Store 路由文件恢复失败：{exc}")
        for p_path,_ in profile_writes:
            try:
                if p_path in profile_originals:
                    write_aggregate_profile(p_path,profile_originals[p_path])
                else:
                    p_path.unlink(missing_ok=True)
            except (Stop,OSError) as exc:
                rb_errors.append(f"规则成品 {p_path.name} 恢复失败：{exc}")
        for path in (conf,cert,key):
            try:
                if path in originals:
                    atomic(path,*originals[path])
                else:
                    path.unlink(missing_ok=True)
            except (Stop,OSError) as exc:
                rb_errors.append(f"文件 {path.name} 恢复失败：{exc}")
        try:
            if before:
                operation(["systemctl","restart" if was_running else "stop","viazen-aggregate.service"])
            else:
                operation(["systemctl","disable","--now","viazen-aggregate.service"],check=False)
                (UNITS/"viazen-aggregate.service").unlink(missing_ok=True)
                operation(["systemctl","daemon-reload"],check=False)
        except (Stop,OSError) as exc:
            rb_errors.append(f"聚合服务状态恢复失败：{exc}")
        if rb_errors:
            raise Stop(f"{primary_exc}；且回滚过程中出现未完全恢复项：{'；'.join(rb_errors)}") from primary_exc
        raise
    if not plan and batch is None and action in ("1","2") and confirm("在当前可信终端显示私密聚合地址"):
        for label in [*formats,*records[name].get("formats",[]),"mihomo","mihomo-standard","mihomo-chain"]:
            print(label,f"https://{url_host(domain)}:{exposed}/{secret}/{label}")


def substore_local_bridge(sub,api,*,planned_port=None,source_record=None):
    if not sub.get("owned") or not STATE.exists() or not active("viazen-substore-guard.service"):
        raise Stop("同机桥接需要本机受管 Sub-Store 和已有 S-UI。")
    state=current()
    if not state.get("public") and state.get("phase")!="跨机恢复待复查":
        raise Stop("同机桥接需要已通过验证的原生 HTTPS 订阅。")
    ip_bridge=bool(ip_identity(sub_host(state)))
    caddy=shutil.which("caddy") if ip_bridge else None
    if ip_bridge and not caddy and planned_port is not None:
        caddy=ensure_web_server_binary("caddy",("caddy.service","caddy-api.service"))
    nginx=shutil.which("nginx")
    if ip_bridge and not caddy:
        raise Stop("IP SAN 回源需要系统维护的 Caddy 2。请先准备官方发行版软件包，核对默认服务是否与现有网站冲突。")
    if not ip_bridge and not nginx:
        raise Stop("需要系统管理的 Nginx 二进制。")
    if sub.get("bridge"):
        raise Stop("已存在同机桥接。本次保留其独立私密地址。")
    authority=sub_host(state)
    local_address="::1" if ip_bridge and ip_identity(authority).version==6 else "127.0.0.1"
    local_family="ip6" if local_address=="::1" else "ip"
    upstream=state["sub_port"]
    source_name="vps-local-"+state["label"]
    if any(item["name"]==source_name for item in api.call("/api/subs")):
        raise Stop("已有同名来源。")
    p=planned_port or port(ask("专用回环 HTTPS 桥接端口",24498))
    if p in used_ports():
        raise Stop("回环端口已占用。")
    if planned_port is None and not confirm("只授权本机 Sub-Store 下载当前 S-UI 原生订阅的固定路径"):
        return
    subscription(state,state["client_name"])
    token=secrets.token_urlsafe(34)
    if source_record:
        previous=urllib.parse.urlsplit(source_record.get("url",""))
        match=re.fullmatch(r"/([A-Za-z0-9_-]{32,96})/native",previous.path)
        if previous.scheme!="https" or not match or previous.query or previous.fragment:
            raise Stop("包内桥接地址不符合受管私密路径。")
        token=match[1]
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
 bind {local_address}
 tls {{$CREDENTIALS_DIRECTORY}}/fullchain.pem {{$CREDENTIALS_DIRECTORY}}/privkey.pem
 @download expression `{{http.request.method}} in ['GET','HEAD'] && {{http.request.uri}} == '{private_route}'`
 handle @download {{
  rewrite * {original_route}
  reverse_proxy https://127.0.0.1:{upstream} {{
   header_up Host {url_host(authority)}:{upstream}
   header_up User-Agent ViaZen/1.1.1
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
        atomic(conf,f"""user www-data;
pid /run/viazen-substore-bridge.pid;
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
   proxy_set_header User-Agent ViaZen/1.1.1;
   proxy_ssl_name {authority};
   proxy_ssl_server_name on;
   proxy_ssl_verify on;
   # Allow public CA chains with two intermediates while retaining full verification.
   proxy_ssl_verify_depth 2;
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
    permitted=f'    meta skuid {uid} oifname "lo" {local_family} daddr {local_address} tcp dport {p} accept\n'
    if ip_bridge:
        permitted+=f"    meta skuid {uid} ct status dnat ct original {local_family} daddr {authority} {local_family} daddr {local_address} tcp dport {p} accept\n"
        anchor="table inet viazen_substore {\n"
        if rendered.count(anchor)!=1:
            raise Stop("无法确认项目拥有的 Sub-Store 出口表。")
        rendered=rendered.replace(anchor,anchor+f"""  chain bridge_route {{
    type nat hook output priority -100; policy accept;
    meta skuid {uid} {local_family} daddr {authority} tcp dport {p} dnat {local_family} to {local_address}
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
            with ssl.create_default_context().wrap_socket(socket.create_connection((local_address,p),timeout=6), server_hostname=authority) as sock:
                sock.sendall(f"GET {path} HTTP/1.1\r\nHost: {url_host(authority)}\r\nConnection: close\r\n\r\n".encode())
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
        proc_list=[{"type":"Script Operator","args":{"mode":"script","content":SUB_NATIVE_NAIVE}}]
        if source_record is None and STATE.is_file():
            try:
                if cn_op:=cn_rename_operator_for_state(json.loads(STATE.read_text())):
                    proc_list.append(cn_op)
            except (OSError,ValueError):
                pass
        source={"noFlow":True,"process":proc_list,
                **(source_record or {}),"name":source_name,"source":"remote","noCache":True,
                "url":f"https://{url_host(authority)}:{p}{private_route}"}
        api.wait_until_ready()
        api.call("/api/subs","POST",source)
        try:
            result=api.call(f"/download/{source_name}/JSON?noCache=true&noFlow=true",raw=True)
            actual=api.call("/api/sub/"+source_name)
            if not json.loads(result) or actual.get("process")!=source["process"] or actual.get("noCache") is not True:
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


def aggregate_url(publication,name,kind="uri-base64"):
    item=publication["collections"][name]
    return f"https://{url_host(publication['domain'])}:{publication['port']}/{item['secret']}/{kind}"


def refresh_local_source(sub,api,state):
    bridge=sub.get("bridge",{})
    source="vps-local-"+state["label"]
    if (not sub.get("owned") or bridge.get("source")!=source or bridge.get("domain")!=sub_host(state) or
            not active("viazen-substore-bridge.service") or not active("viazen-substore-guard.service")):
        raise Stop("未发现与当前 S-UI 相符的运行中受管聚合桥接。")
    path="/api/sub/"+source
    before=api.call(path)
    parsed=urllib.parse.urlsplit(before.get("url",""))
    if (before.get("source")!="remote" or parsed.scheme!="https" or parsed.hostname!=bridge["domain"] or
            parsed.port!=bridge["port"] or parsed.username or parsed.password or parsed.query or parsed.fragment or
            not re.fullmatch(r"/[A-Za-z0-9_-]+/native",parsed.path)):
        raise Stop("同名来源与受管桥接不一致，保留当前来源。")
    if before.get("noCache") is not True:
        api.call(path,"PATCH",{"noCache":True})
    actual=api.call(path)
    if actual.get("noCache") is not True or any(actual.get(key)!=before.get(key) for key in ("source","url","process")):
        raise Stop("同机来源刷新设置未通过官方回读。")
    return source


def has_naive_operator(process):
    for item in process or []:
        if not isinstance(item,dict) or item.get("type")!="Script Operator":
            continue
        content=(item.get("args") or {}).get("content","")
        if content==SUB_NATIVE_NAIVE or ("naive+https://" in content and "http2://" in content):
            return True
    return False


def is_viazen_managed_vps_source(record,sub_state=None):
    if not isinstance(record,dict) or record.get("source")!="remote":
        return False,"non-remote"
    name=record.get("name","")
    sub_info=sub_state if isinstance(sub_state,dict) else (json.loads(SUBSTATE.read_text()) if SUBSTATE.is_file() else {})
    if name and name==sub_info.get("bridge",{}).get("source"):
        return True,"bridge"
    if name and name in set(sub_info.get("managed_vps_sources") or []):
        return True,"registered"
    if not name.startswith("vps-"):
        return False,"non-vps"
    # Legacy pre-tracking ViaZen self-hosted VPS source signature: noFlow=True, clean HTTPS URL, no custom foreign UA.
    parsed=urllib.parse.urlsplit(str(record.get("url") or ""))
    if (record.get("noFlow") is not True or record.get("ua") not in ("",None,"ViaZen/1.1.1") or
            parsed.scheme!="https" or not parsed.hostname or parsed.username or parsed.password or
            parsed.query or parsed.fragment or len(parsed.path)<2):
        return False,"unmanaged"
    return True,"legacy-viazen"


def upgrade_substore_sources(api,sub_state=None):
    upgraded=[]
    skipped=[]
    unmanaged=[]
    applied=[]
    try:
        for row in api.call("/api/subs"):
            name=row.get("name","")
            if row.get("source")!="remote":
                continue
            path="/api/sub/"+urllib.parse.quote(name,safe="")
            before=api.call(path)
            managed,kind=is_viazen_managed_vps_source(before,sub_state)
            if not managed:
                if name.startswith("vps-"):
                    unmanaged.append(name)
                continue
            existing_process=list(before.get("process") or [])
            patch={}
            if not has_naive_operator(existing_process):
                patch["process"]=[*existing_process,{"type":"Script Operator","args":{"mode":"script","content":SUB_NATIVE_NAIVE}}]
            if kind!="bridge" and not name.startswith("vps-local-") and not before.get("ua"):
                patch["ua"]="ViaZen/1.1.1"
            if not patch:
                skipped.append(name)
                continue
            orig_snapshot={"process":existing_process}
            if "ua" in patch:
                orig_snapshot["ua"]=before.get("ua","")
            api.call(path,"PATCH",patch)
            applied.append((path,name,orig_snapshot))
            actual=api.call(path)
            actual_proc=list(actual.get("process") or [])
            if (actual.get("source")!=before.get("source") or actual.get("url")!=before.get("url") or
                    actual.get("noCache")!=before.get("noCache") or actual.get("noFlow")!=before.get("noFlow") or
                    not has_naive_operator(actual_proc) or actual_proc[:len(existing_process)]!=existing_process):
                raise Stop(f"受管自建来源 {name} 继承 Naive 转换未通过回读或原有配置发生偏移。")
            upgraded.append(name)
    except (Stop,OSError,ValueError,http.client.HTTPException,KeyboardInterrupt) as err:
        rollback_failed=[]
        for rpath,rname,rsnap in reversed(applied):
            try:
                api.call(rpath,"PATCH",rsnap)
            except (Stop,OSError,ValueError,http.client.HTTPException):
                rollback_failed.append(rname)
        if rollback_failed:
            raise Stop(f"受管自建来源升级中断且部分回退失败（未还原：{','.join(rollback_failed)}，可重新运行续接）：{err}") from None
        raise Stop(f"受管自建来源升级中断，已还原本次已修改来源：{err}") from None
    return upgraded,skipped,unmanaged


def automatic_aggregate(state,plan,dns_token):
    sub=json.loads(SUBSTATE.read_text())
    if not sub.get("owned") or not active("viazen-substore-guard.service"):
        raise Stop("正式聚合仅适用于已验证的本机受管 Sub-Store。")
    ensure_nginx()
    api=SubStore(sub)
    if not sub.get("bridge"):
        substore_local_bridge(sub,api,planned_port=plan["bridge_port"])
    source=refresh_local_source(sub,api,state)
    name=plan["collection"]
    if any(row["name"]==name for row in api.call("/api/collections")):
        if api.call("/api/collection/"+name).get("subscriptions")!=[source]:
            raise Stop("已有同名集合的来源不同，保留现有集合。")
    else:
        save_sub_collection(api,name,[source])
    raw=api.call(f"/download/collection/{name}/JSON?noCache=true&noFlow=true",raw=True)
    nodes=json.loads(raw)
    if not isinstance(nodes,list) or not nodes:
        raise Stop("正式集合的实时刷新未返回节点。")
    substore_publish(sub,api,plan=plan,dns_token=dns_token)
    print("正式聚合 HTTPS 已核验。官方集合实时刷新",len(nodes),"条。")


def published_aggregate(plan):
    if not SUBSTATE.is_file() or not active("viazen-aggregate.service") or not active("viazen-substore-bridge.service"):
        return None
    publication=json.loads(SUBSTATE.read_text()).get("publication",{})
    if (publication.get("domain"),publication.get("port"))!=(plan["host"],plan["port"]):
        return None
    if ipv6_enabled(plan) and tuple(publication.get("origin_addresses",[]))!=selected_addresses(plan):
        return None
    if publication.get("collections",{}).get(plan["collection"],{}).get("enabled"):
        return publication
    return None


def show_aggregate(publication,name):
    formats=publication["collections"][name].get("formats",[])
    cur_variant=normalize_mihomo_variant(publication.get("mihomo_variant"),"standard")
    variant_label="Chain 链式增强版（推荐）" if cur_variant=="chain" else "Standard 标准分流版"
    print("当前默认 Mihomo 规则版本：",variant_label,"（切换见菜单 05 → 15）")
    unavailable=""
    try:
        aggregate_qr_tools()
    except (Stop,OSError):
        unavailable="发行版 qrencode 安装失败或软件源不可用，请复制上方完整订阅地址。"
    display_share("正式聚合 Base64 HTTPS 下载",aggregate_url(publication,name),qr=True,qr_unavailable=unavailable)
    for kind in dict.fromkeys(("uri","mihomo","mihomo-standard","mihomo-chain","mihomo-provider","shadowrocket-conf","substore-json",*formats)):
        display_share("正式聚合 "+kind,aggregate_url(publication,name,kind))


def aggregate_qr_tools():
    if not shutil.which("qrencode"):
        operation(["apt-get","-o","DPkg::Lock::Timeout=120","install","-y","--no-install-recommends","qrencode"],
                  timeout=240,name="安装发行版二维码编码器")
        if not shutil.which("qrencode"):
            raise Stop("安装后未找到发行版 qrencode。")


STORE_ADMIN_SERVICE="viazen-substore-admin.service"
STORE_ADMIN_PASSWORD=Path("/run/viazen-store-secret/password")
STORE_FRONTEND_CHUNK="/chunks/main-b92f5609.js"
STORE_COPY_PREFIX="Ve=()=>c(this,null,function*(){var e;"
STORE_COPY_ACTION='if(window.location.protocol==="https:"&&new URL(L.value,window.location.href).origin===window.location.origin)return Me();'


def check_store_admin_prereqs(nginx):
    capabilities=operation([nginx,"-V"])
    if b"--with-http_sub_module" not in capabilities.stderr+capabilities.stdout:
        raise Stop("当前 Nginx 缺少 http_sub_module，无法安全应用 Sub-Store 复制按钮补丁，已保留原配置。")
    chunk=SUBROOT/"web"/STORE_FRONTEND_CHUNK.lstrip("/")
    if chunk.is_symlink() or not chunk.is_file():
        raise Stop("未找到固定 Sub-Store 前端资源文件，无法安全应用复制按钮补丁，已保留原配置。")
    marker=(STORE_COPY_PREFIX+"const t=").encode()
    if chunk.read_bytes().count(marker)!=1:
        raise Stop("固定 Sub-Store 前端资源与复制按钮补丁锚点不匹配，已保留原配置。")


def store_admin_ipv6_ready(state,domain,*,existing_conf=b"",network=None):
    if network:
        if state and not ipv4_enabled(state):
            return False,"纯 IPv6 主机不支持 IPv4 来源白名单，请改用独立密码或 SSH 管理。"
        return False,"来源白名单仅支持 IPv4 范围，管理入口保持 IPv4 监听与 IPv6 防火墙拦截。"
    if not state or not ipv6_enabled(state):
        return False,""
    addr6=state_ipv6(state)
    addr6_obj=ip_identity(addr6)
    if not addr6_obj or addr6_obj.version!=6 or not addr6_obj.is_global:
        return False,"本机登记的 IPv6 地址不是有效公网地址，管理入口保持 IPv4 监听与 IPv6 防火墙拦截。"
    host_v6={ip_identity(x).compressed for x in public_ipv6_candidates() if ip_identity(x) and ip_identity(x).version==6}
    if addr6 not in host_v6:
        return False,"本机未检测到匹配的公网 IPv6 地址，管理入口无法启用 IPv6 监听。"
    dom_ip=ip_identity(domain)
    if dom_ip:
        if dom_ip.version!=6:
            return False,""
        if dom_ip.compressed!=addr6:
            return False,f"管理入口 IPv6 地址（{dom_ip.compressed}）与本机登记公网 IPv6（{addr6}）不匹配，已拒绝启用 IPv6 监听。"
        return True,""
    dns_ips=(verify_direct_dns(domain,selected_addresses(state)) if SMART_DNS is not None and
             domain in SMART_DNS.records else dns_addresses(domain))
    dns_v6={ip_identity(x).compressed for x in dns_ips if ip_identity(x) and ip_identity(x).version==6}
    if not dns_v6:
        return False,"管理域名尚未配置 AAAA 记录，当前无法启用 IPv6 监听；配置匹配 AAAA 后可重跑 05 → 10 → 1 启用。"
    if dns_v6!={addr6}:
        return False,f"管理域名 AAAA 记录（{', '.join(sorted(dns_v6))}）与本机公网 IPv6（{addr6}）不匹配，已拒绝启用 IPv6 监听并保持 IPv6 防火墙拦截。"
    return True,""


def store_admin_host(state):
    zone=state.get("zone","")
    if not zone:
        return valid_ip(state["address"])
    domain=host(f"store-{state['label']}.{zone}")
    reserved={state["domain"],sub_host(state),state.get("native_admin",{}).get("host"),
              state.get("remote_panel",{}).get("domain"),(state.get("wizard",{}).get("admin") or {}).get("host"),
              *(entry["host"] for entry in state.get("ingress",{}).values())}
    if domain in reserved:
        raise Stop("Sub-Store 管理域名与已有入口冲突。请保留 SSH 管理。")
    return domain


def store_admin_choice(taken,*,pure_ipv6=False):
    prompt="Sub-Store 管理：1 HTTPS 独立密码；3 仅 SSH" if pure_ipv6 else "Sub-Store 管理：1 HTTPS 独立密码；2 HTTPS 密码及来源白名单；3 仅 SSH"
    choice=ask(prompt,1)
    if choice=="3":
        return None
    if choice=="2" and pure_ipv6:
        raise Stop("纯 IPv6 主机不支持 IPv4 来源白名单，请选择 1 独立密码或 3 仅 SSH。")
    if choice not in ("1","2"):
        raise Stop("Sub-Store 管理模式无效。")
    p=port(ask("独立 HTTPS 管理 TCP 端口",next((n for n in range(24499,24599) if n not in taken),None)))
    if p in taken:
        raise Stop("所选端口已占用或保留。")
    network=None
    if choice=="2":
        try:
            allowed=ipaddress.IPv4Network(ask("允许访问的公网 IPv4 或 CIDR"),strict=False)
        except ValueError:
            raise Stop("请输入有效的 IPv4 地址或 CIDR。") from None
        if not allowed.network_address.is_global or not allowed.broadcast_address.is_global or allowed.prefixlen<8:
            raise Stop("请选择明确的公网 IPv4 来源范围。动态 IP 可使用密码模式或 SSH。")
        network=str(allowed)
    return {"port":p,"network":network}


def nginx_http2_mode(nginx_bin=None):
    binary=nginx_bin or shutil.which("nginx")
    if not binary:
        return ""
    try:
        res=subprocess.run([binary,"-V"],capture_output=True,text=True,timeout=5)
        info=(res.stderr or "")+(res.stdout or "")
    except (OSError,subprocess.SubprocessError):
        return ""
    if "--with-http_v2_module" not in info:
        return ""
    ver=re.search(r"nginx/(\d+)\.(\d+)\.(\d+)",info)
    if ver and tuple(map(int,ver.groups()))>=(1,25,1):
        return "directive"
    return "listen"


def store_admin_config(domain,p,network,backend,chain,key,auth,*,ipv6=False,ipv4=True,http2_mode=None,browser_compat=True,no_temp_file=None,share_file=None,share_public_host=True):
    authority=url_host(domain)
    origin=f"https://{authority}:{p}"
    source_acl=f"allow 127.0.0.1;\n      allow ::1;\n      allow {network};\n      deny all;" if network else ""
    h2=(nginx_http2_mode() if http2_mode is None else http2_mode) if browser_compat else ""
    h2_flag=" http2" if h2=="listen" else ""
    h2_dir="    http2 on;\n" if h2=="directive" else ""
    listen4=f"listen {'0.0.0.0' if ipv4 else '127.0.0.1'}:{p} ssl{h2_flag};"
    listen6=f"listen [::]:{p} ssl{h2_flag} ipv6only=on;" if ipv6 else ""
    host_header=re.escape(authority)+f":{p}"
    # The server rejects any Host other than this registered public authority.
    # Forward exactly that validated Host so the Node share renderer can avoid routing its own URL through an upstream proxy.
    share_host_header="      proxy_set_header Host $http_host;\n" if share_public_host else ""
    index_encoding='    / "";\n    /index.html "";\n' if browser_compat else ""
    no_temp=browser_compat if no_temp_file is None else no_temp_file
    allow_file=browser_compat if share_file is None else share_file
    share_pattern="^/share/(sub|col|file)/" if allow_file else "^/share/(sub|col)/"
    buffer_directives="  proxy_buffers 16 16k;\n  proxy_busy_buffers_size 32k;\n  proxy_max_temp_file_size 0;\n" if no_temp else ""
    manifest_filters="""      sub_filter '<link rel="manifest" href="/manifests.json" />' '<link rel="manifest" crossorigin="use-credentials" href="/manifests.json" />';
      sub_filter '<link rel="manifest" href="/manifest.webmanifest">' '<link rel="manifest" crossorigin="use-credentials" href="/manifest.webmanifest">';
""" if browser_compat else ""
    return f"""user www-data;
pid /run/viazen-substore-admin.pid;
error_log /dev/null crit;
events {{ worker_connections {256 if browser_compat else 64}; }}
http {{
  access_log off;
  server_tokens off;
{buffer_directives}  map_hash_bucket_size 512;
  limit_req_zone $binary_remote_addr zone=store_ip:1m rate=5r/s;
  limit_req_zone $server_name zone=store_total:1m rate=20r/s;
  limit_req_zone $binary_remote_addr zone=store_share_ip:1m rate=5r/s;
  limit_req_zone $server_name zone=store_share_total:1m rate=20r/s;
  limit_req_status 429;
  map $uri $store_admin_accept_encoding {{
    default $http_accept_encoding;
{index_encoding}    {STORE_FRONTEND_CHUNK} "";
  }}
  map "$request_method:$http_origin" $store_method_allowed {{
    default 0;
    ~^(GET|HEAD):$ 1;
    "GET:{origin}" 1;
    "HEAD:{origin}" 1;
    "POST:{origin}" 1;
    "PUT:{origin}" 1;
    "PATCH:{origin}" 1;
    "DELETE:{origin}" 1;
  }}
  server {{
    {listen4}
    {listen6}
{h2_dir}    server_name "{authority}";
    ssl_certificate {chain};
    ssl_certificate_key {key};
    ssl_protocols TLSv1.2 TLSv1.3;
    if ($http_host !~* "^{host_header}$") {{ return 421; }}
    # The offline precache of the pinned frontend queues dozens of requests on
    # the authenticated origin. Keep its browser management online and its
    # existing rate limits intact.
    location = /sw.js {{
      add_header Cache-Control "no-store" always;
      return 404;
    }}
    location = /share {{ return 404; }}
    location ^~ /share/ {{
      if ($request_uri !~ "{share_pattern}") {{ return 404; }}
      if ($request_method !~ ^(GET|HEAD)$) {{ return 405; }}
      limit_req zone=store_share_ip burst=20 nodelay;
      limit_req zone=store_share_total burst=40 nodelay;
      proxy_pass_request_headers off;
      proxy_pass_request_body off;
      proxy_set_header Content-Length "";
{share_host_header}      proxy_set_header User-Agent $http_user_agent;
      proxy_set_header Accept $http_accept;
      proxy_hide_header Cache-Control;
      proxy_hide_header Access-Control-Allow-Origin;
      proxy_hide_header Access-Control-Allow-Credentials;
      add_header Cache-Control "private, no-store" always;
      add_header Referrer-Policy "no-referrer" always;
      add_header X-Content-Type-Options nosniff always;
      proxy_pass http://127.0.0.1:{backend};
    }}
    location / {{
      if ($request_uri ~ "^/share/") {{ return 404; }}
      if ($http_sec_fetch_site ~ "^(same-site|cross-site)$") {{ return 403; }}
      if ($store_method_allowed = 0) {{ return 403; }}
      satisfy all;
      {source_acl}
      auth_basic "ViaZen Sub-Store";
      auth_basic_user_file {auth};
      # Preserve the old immediate allowances and rates. Queue a bounded
      # excess so loading an editor beside API refreshes does not drop chunks.
      limit_req zone=store_ip burst=72 delay=40;
      limit_req zone=store_total burst=112 delay=80;
      add_header X-Frame-Options DENY always;
      add_header Referrer-Policy no-referrer always;
      add_header Cache-Control no-store always;
      proxy_hide_header Access-Control-Allow-Origin;
      proxy_hide_header Access-Control-Allow-Credentials;
      proxy_set_header Host $http_host;
      proxy_set_header X-Forwarded-Proto https;
      proxy_set_header X-Forwarded-Host "";
      proxy_set_header X-Forwarded-For $remote_addr;
      proxy_set_header Authorization "";
      proxy_set_header Accept-Encoding $store_admin_accept_encoding;
      sub_filter_types application/javascript text/javascript;
      sub_filter '{STORE_COPY_PREFIX}const t=' '{STORE_COPY_PREFIX}{STORE_COPY_ACTION}const t=';
{manifest_filters}      # The map enforces the public origin. The loopback API keeps its default CORS policy.
      proxy_set_header Origin "";
      proxy_pass http://127.0.0.1:{backend};
    }}
  }}
}}
"""


def store_admin_alpn(domain,p,addr="127.0.0.1"):
    ctx=ssl.create_default_context()
    ctx.set_alpn_protocols(["h2","http/1.1"])
    with socket.create_connection((addr,p),timeout=5) as raw:
        with ctx.wrap_socket(raw,server_hostname=domain) as channel:
            return channel.selected_alpn_protocol() or "http/1.1"


def _store_admin_raw_request(domain,p,method,path,extra=None,*,addr="127.0.0.1"):
    ctx=ssl.create_default_context()
    with socket.create_connection((addr,p),timeout=5) as raw:
        with ctx.wrap_socket(raw,server_hostname=domain) as conn:
            headers={"Host":f"{url_host(domain)}:{p}","Connection":"close","Content-Length":"0",**(extra or {})}
            request=f"{method} {path} HTTP/1.1\r\n"+"".join(f"{k}: {v}\r\n" for k,v in headers.items())
            conn.sendall((request+"\r\n").encode("ascii"))
            with contextlib.closing(http.client.HTTPResponse(conn,method=method)) as reply:
                reply.begin()
                body=reply.read(2*1024**2)
                return reply.status,{k.lower():v for k,v in reply.getheaders()},body


def check_store_browser_environment(body):
    try:
        payload=json.loads(body)
        if payload["status"]=="success" and payload["data"]["backend"]:
            return
    except (TypeError,ValueError,KeyError):
        pass
    raise Stop("Sub-Store 后台初始化请求未返回官方环境信息。")


def _store_admin_ephemeral_frontend_probe(domain,sub,nginx,chain,key):
    with tempfile.TemporaryDirectory(prefix="viazen-store-probe-",dir="/run") as folder:
        work=Path(folder)
        work.chmod(0o755)
        tmp_password,tmp_auth=nginx_auth(work/"auth","viazen-store")
        with socket.socket() as selector:
            selector.bind(("127.0.0.1",0))
            tmp_port=selector.getsockname()[1]
        tmp_conf=work/"nginx.conf"
        cfg=store_admin_config(domain,tmp_port,None,sub["port"],chain,key,tmp_auth,ipv6=False,ipv4=False)
        cfg=cfg.replace("/run/viazen-substore-admin.pid",str(work/"nginx.pid"))
        atomic(tmp_conf,cfg)
        operation([nginx,"-t","-c",tmp_conf],name="核验临时受控回环前端探针配置")
        proc=subprocess.Popen([nginx,"-c",tmp_conf,"-g","daemon off;"],
                              stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
        try:
            token=base64.b64encode(("viazen-store:"+tmp_password).encode()).decode()
            auth_hdr={"Authorization":"Basic "+token}
            api_path=f"/{sub['prefix']}/api/subs"
            env_path=f"/{sub['prefix']}/api/utils/env"
            for attempt in range(20):
                try:
                    if _store_admin_raw_request(domain,tmp_port,"GET","/")[0]==401:
                        break
                except OSError:
                    if attempt==19:
                        raise Stop("临时受控回环前端探针未就绪。") from None
                    time.sleep(.15)
            for path in ("/","/manifests.json",api_path,STORE_FRONTEND_CHUNK,env_path):
                status,_,body=_store_admin_raw_request(domain,tmp_port,"GET",path,{**auth_hdr,"Sec-Fetch-Site":"same-origin"})
                if status!=200:
                    raise Stop(f"临时受控回环复验 {path} 未返回 200。")
                if path=="/" and body.count(b'crossorigin="use-credentials" href="/manifest')!=2:
                    raise Stop("官方前端 Manifest 未按预期携带管理凭据。")
                if path==STORE_FRONTEND_CHUNK and STORE_COPY_ACTION.encode() not in body:
                    raise Stop("官方前端复制按钮未接入订阅分享（受控回环复验未命中）。")
                if path==env_path:
                    check_store_browser_environment(body)
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()


def _store_admin_positive_share_probe(domain,p,sub):
    api=SubStore(sub)
    prior_remnants=[]
    try:
        prior_remnants=sorted({
            *(r.get("name","") for r in api.call("/api/subs") if str(r.get("name","")).startswith("viazen-probe-")),
            *(r.get("name","") for r in api.call("/api/collections") if str(r.get("name","")).startswith("viazen-probe-")),
        })
    except (Stop,OSError,ValueError,http.client.HTTPException):
        prior_remnants=[]
    tag="viazen-probe-"+secrets.token_hex(4)
    src_vless=tag+"-vless"
    src_naive=tag+"-naive"
    col_name=tag+"-col"
    vless_uri=(f"vless://b38f0c01-fd33-49df-a6c9-a9bdf1bfd639@probe.example.test:4443"
               f"?security=tls&type=ws&path=%2Fprobe#{tag}")
    naive_json=json.dumps({"name":tag+"-n","type":"naive","server":"naive.example.test","port":443,
                           "username":"probe","password":"probe","sni":"naive.example.test"})
    created_subs=[]
    created_col=False
    tok_created=""
    tok_revoked=False
    primary_err=None
    try:
        api.call("/api/subs","POST",{"name":src_vless,"source":"local","content":vless_uri})
        created_subs.append(src_vless)
        api.call("/api/subs","POST",{"name":src_naive,"source":"local","content":naive_json})
        created_subs.append(src_naive)
        save_sub_collection(api,col_name,[src_vless,src_naive])
        created_col=True
        tok_created=api.call("/api/token","POST",{"payload":{"type":"col","name":col_name},"options":{}})["token"]
        share_path=f"/share/col/{col_name}?token={tok_created}"
        # 1. Cross-site V2Ray GET: must return 200, private no-store, non-HTML, zero blank lines after Base64 decode
        st,hdrs,body=_store_admin_raw_request(domain,p,"GET",share_path,
                                              {"Sec-Fetch-Site":"cross-site","User-Agent":"v2rayNG/2.1"})
        if (st!=200 or "private, no-store" not in hdrs.get("cache-control","") or
                "text/html" in hdrs.get("content-type","")):
            raise Stop("有效官方分享 V2Ray 正向自检未通过（状态码或响应头异常）。")
        try:
            decoded=base64.b64decode(body.strip(),validate=True).decode()
        except Exception:
            raise Stop("有效官方分享 V2Ray 正文 Base64 解码失败。") from None
        lines=decoded.split("\n")
        if len(lines)!=1 or not lines[0].startswith("vless://") or "probe.example.test" not in lines[0]:
            raise Stop("有效官方分享 V2Ray 正文节点数异常或含空行。")
        # 2. HEAD semantics: 200, no body, private no-store
        st_h,hdrs_h,body_h=_store_admin_raw_request(domain,p,"HEAD",share_path)
        if st_h!=200 or body_h!=b"" or "private, no-store" not in hdrs_h.get("cache-control",""):
            raise Stop("有效官方分享 HEAD 正向自检未通过。")
        # 3. Clash Verge / Android CMFA default full profile vs explicit ClashMeta Provider & Standard/Chain variants
        st_v,_,body_v=_store_admin_raw_request(domain,p,"GET",share_path,{"User-Agent":"clash-verge/v2.5.10"})
        st_a,_,body_a=_store_admin_raw_request(domain,p,"GET",share_path,{"User-Agent":"ClashMetaForAndroid/2.11.5.Meta"})
        st_m,_,body_m=_store_admin_raw_request(domain,p,"GET",share_path+"&target=ClashMeta",{"User-Agent":"clash-verge/v2.5.10"})
        st_vc,_,body_vc=_store_admin_raw_request(domain,p,"GET",share_path+"&variant=chain",{"User-Agent":"clash-verge/v2.5.10"})
        st_vs,_,body_vs=_store_admin_raw_request(domain,p,"GET",share_path+"&variant=standard",{"User-Agent":"clash-verge/v2.5.10"})
        st_vb,_,_=_store_admin_raw_request(domain,p,"GET",share_path+"&variant=bogus",{"User-Agent":"clash-verge/v2.5.10"})
        share_self_rule=('"DOMAIN,'+domain+',DIRECT"').encode("utf-8")
        if (st_v!=200 or st_a!=200 or st_m!=200 or st_vc!=200 or st_vs!=200 or st_vb!=404 or
                any(share_self_rule not in body for body in (body_v,body_a,body_vc,body_vs)) or
                not body_m.startswith(b"proxies:") or b"proxy-groups:" in body_m or
                not body_v.startswith(b"proxies:") or b"proxy-groups:" not in body_v or
                not body_a.startswith(b"proxies:") or b"proxy-groups:" not in body_a or
                "🔗 共享前置".encode("utf-8") not in body_vc or "【共享】".encode("utf-8") not in body_vc or
                "🔗 共享前置".encode("utf-8") in body_vs or b"Google FCM" not in body_vs or
                (b"MATCH,ViaZen" not in body_v and "MATCH,漏网流量".encode("utf-8") not in body_v) or
                (b"MATCH,ViaZen" not in body_a and "MATCH,漏网流量".encode("utf-8") not in body_a)):
            raise Stop("有效官方分享 Clash Verge / Android 完整配置与 Provider 区分自检未通过。")
        # 4. Revoke token and verify immediate 404
        api.call(f"/api/token/{tok_created}?type=col&name={col_name}","DELETE")
        tok_revoked=True
        st_rev,_,_=_store_admin_raw_request(domain,p,"GET",share_path)
        if st_rev!=404:
            raise Stop("撤销临时分享 Token 后未立即拒绝访问。")
    except BaseException as err:
        primary_err=err
        raise
    finally:
        cleanup_errors=[]
        if tok_created and not tok_revoked:
            try:
                api.call(f"/api/token/{tok_created}?type=col&name={col_name}","DELETE")
                tok_revoked=True
            except (Stop,OSError,ValueError,http.client.HTTPException):
                cleanup_errors.append(f"临时分享令牌撤销失败（集合 {col_name}）")
        if created_col:
            try:
                api.call(f"/api/collection/{col_name}","DELETE")
            except (Stop,OSError,ValueError,http.client.HTTPException):
                cleanup_errors.append(f"临时集合 {col_name} 删除失败")
        for src in reversed(created_subs):
            try:
                api.call(f"/api/sub/{src}","DELETE")
            except (Stop,OSError,ValueError,http.client.HTTPException):
                cleanup_errors.append(f"临时来源 {src} 删除失败")
        if tok_created:
            try:
                st_post,_,_=_store_admin_raw_request(domain,p,"GET",f"/share/col/{col_name}?token={tok_created}")
                if st_post!=404:
                    cleanup_errors.append(f"临时分享令牌撤销后回检返回 HTTP {st_post}（预期 404）")
            except (Stop,OSError,ValueError,http.client.HTTPException):
                cleanup_errors.append("临时分享令牌失效回检失败")
        if created_subs or created_col or tok_created:
            try:
                rem_subs=[s for s in created_subs if any(r.get("name")==s for r in api.call("/api/subs"))]
                if rem_subs:
                    cleanup_errors.append("回读仍存在临时来源：" + ",".join(rem_subs))
                if created_col and any(r.get("name")==col_name for r in api.call("/api/collections")):
                    cleanup_errors.append(f"回读仍存在临时集合：{col_name}")
                if tok_created and any((t.get("payload") or {}).get("name")==col_name for t in api.call("/api/tokens")):
                    cleanup_errors.append(f"回读仍存在临时集合 {col_name} 的分享令牌")
            except (Stop,OSError,ValueError,http.client.HTTPException):
                cleanup_errors.append(f"清理后 Sub-Store 状态回读失败（临时前缀 {tag}）")
        if cleanup_errors:
            summary="；".join(dict.fromkeys(cleanup_errors))
            note=f"正向分享临时测试数据未确认清零（前缀 {tag}，未触碰用户原有数据，请在 Sub-Store 核对并手动删除残留）：{summary}"
            if primary_err is not None:
                raise Stop(f"{primary_err}；另：{note}") from None
            raise Stop(note)
    return {"passed":True,"cleanup_verified":True,"token_revoked_verified":True,"tag":tag,"prior_probe_remnants":prior_remnants}


def store_admin_https_probe(domain,p,sub,password=None,*,nginx=None,chain=None,key=None,positive_share=True):
    token=base64.b64encode(("viazen-store:"+password).encode()).decode() if password else ""
    api_path=f"/{sub['prefix']}/api/subs"
    env_path=f"/{sub['prefix']}/api/utils/env"
    denied_share="/share/col/viazen-health-check?token="+secrets.token_urlsafe(18)
    denied_file="/share/file/viazen-health-check?token="+secrets.token_urlsafe(18)
    checks=[
        ("GET","/",{},401),
        ("GET","/manifests.json",{},401),
        ("GET","/manifest.webmanifest",{},401),
        ("GET","/sw.js",{},404),
        ("GET",api_path,{},401),
        ("GET",env_path,{},401),
        ("GET",STORE_FRONTEND_CHUNK,{},401),
        ("GET",api_path,{"Authorization":"Basic invalid"},401),
        ("GET",api_path,{"Sec-Fetch-Site":"cross-site"},403),
        ("POST",api_path,{"Origin":"https://invalid.example"},403),
        ("GET",denied_share,{"Sec-Fetch-Site":"cross-site"},404),
        ("HEAD",denied_share,{},404),
        ("GET","/share/col/viazen-health-check",{},404),
        ("POST",denied_share,{},405),
        ("GET",denied_file,{"Sec-Fetch-Site":"cross-site"},404),
        ("HEAD",denied_file,{},404),
        ("GET","/share/file/viazen-health-check",{},404),
        ("POST",denied_file,{},405),
    ]
    if password:
        checks.extend(("GET",path,{"Authorization":"Basic "+token,"Sec-Fetch-Site":"same-origin"},200)
                      for path in ("/","/manifests.json",api_path,STORE_FRONTEND_CHUNK,env_path))
    for method,path,extra,expected in checks:
        status,hdrs,body=_store_admin_raw_request(domain,p,method,path,extra)
        if (status!=expected or path.startswith("/share/") and
                "private, no-store" not in hdrs.get("cache-control","")):
            raise Stop("Sub-Store HTTPS 的管理认证或分享路径隔离复验失败。")
        if expected==200 and path==STORE_FRONTEND_CHUNK and STORE_COPY_ACTION.encode() not in body:
            raise Stop("官方前端复制按钮未接入订阅分享。")
        if expected==200 and path=="/" and body.count(b'crossorigin="use-credentials" href="/manifest')!=2:
            raise Stop("官方前端 Manifest 未按预期携带管理凭据。")
        if expected==200 and path==env_path:
            check_store_browser_environment(body)
    pos_info=_store_admin_positive_share_probe(domain,p,sub) if positive_share else None
    ephemeral_ok=False
    auth_mode="live-password"
    if not password:
        if nginx and chain and key:
            _store_admin_ephemeral_frontend_probe(domain,sub,nginx,chain,key)
            ephemeral_ok=True
            auth_mode="ephemeral-loopback-probe"
        else:
            auth_mode="unauthenticated-only"
    return {
        "auth_mode":auth_mode,
        "live_unauth_isolation_verified":True,
        "live_positive_share_verified":bool(pos_info and pos_info.get("passed")),
        "live_positive_share_cleanup_verified":bool(pos_info and pos_info.get("cleanup_verified")),
        "live_auth_frontend_verified":bool(password),
        "ephemeral_frontend_probe_verified":ephemeral_ok,
        "frontend_verified":bool(password),
        "real_browser_verified":False,
        "public_reachability_verified":False,
        "prior_probe_remnants":(pos_info or {}).get("prior_probe_remnants",[]),
    }


@contextlib.contextmanager
def store_share_runtime(sub, *, restore=False):
    live=SUBROOT/"sub-store.bundle.js"
    original=SUBROOT/"sub-store.upstream.js"
    if live.is_symlink() or original.is_symlink() or not live.is_file():
        raise Stop("未找到本机受管的官方 Sub-Store 程序。")
    before=live.read_bytes()
    upstream=original.read_bytes() if original.is_file() else before
    patched=substore_share_bundle(upstream)
    known_share_digests={
        "bdb005f46a847f4225b72006b2a82e52cd01af25ed4c86dc5cb17201ad53da62",  # RC16.2, unchanged bundle in RC16.3
        "848b1c82cea795532b837cf7c9ad664f6b329454fac2fae015db692a5d91d67f",  # RC16.1 frozen
        "3487f2e31a978ea17d0b4a2f41def4565d4ae865dc90301eb0208c344e2ff256",
        "e0649fb41b8723b79362c2f57cbafe6e94f4ed42ec76c7d574c8f4dfbe4bd043",
        "6e222ea01c39390f8c7a88ed2f12c366f72f8f04d5937e995277acbe6de21b3c",
        "ddfc58c3c5fa05ace30b277617af79391682e7a1cf0aa9d95c276a5b15277fc9",
        "e3ee091e16f9182b08b23518f0337997a4d6be6c7831f7312fe29683b2363752",
        "d3c08f857b09a48df40c57cda494c07022564c6b40ec8dba41ffae998553d449",
        "288d923bc638871882b52d670795503b7d64371b9a0cf960a33de84cc7c1d947",
        "d1a03b1b141933f239a44043a959ffecdc5b882d4e030ed4c4c5d7beaf73f9ae",
        "3b6b547d68981afbb1723653fa278a7c06d31534aaf5749449f1898a4bbd4cb8",
        "bc5e52399b34376dba1e301a7ca95fdb1cf8dbfc1f3be8bde128711039c02612",
    }
    if before not in (upstream,patched) and hashlib.sha256(before).hexdigest() not in known_share_digests:
        raise Stop("在用 Sub-Store 文件与已审核的固定包及修订均不匹配。")
    target=upstream if restore else patched
    if target==before:
        yield
        return
    if not original.exists():
        atomic(original,upstream,0o644)
    running=[service for service in (STORE_ADMIN_SERVICE,"viazen-aggregate.service") if active(service)]

    def restart():
        operation(["systemctl","restart","viazen-substore.service"])
        SubStore(sub).wait_until_ready()
        substore_health(sub)
        for service in running:
            if not active(service):
                operation(["systemctl","start",service])

    try:
        atomic(live,target,0o644)
        restart()
        yield
    except (Stop,OSError,ValueError,http.client.HTTPException,KeyboardInterrupt):
        atomic(live,before,0o644)
        restart()
        raise


def repair_store_admin(entry,sub,*,restore=False,ipv6=None,state=None):
    if not sub.get("owned") or not active(STORE_ADMIN_SERVICE):
        raise Stop("需要本机受管且运行中的 Sub-Store HTTPS 管理入口。")
    substore_health(sub)
    nginx=shutil.which("nginx")
    if not nginx:
        raise Stop("缺少现有管理入口使用的 Nginx。")
    location=BASE/"substore-admin"
    conf=location/"nginx.conf"
    backup=location/"nginx.pre-share.conf"
    chain,key=(location/n for n in ("fullchain.pem","privkey.pem"))
    auth=Path("/etc/viazen-store-auth/users")
    if conf.is_symlink() or backup.is_symlink() or not all(f.is_file() for f in (conf,chain,key,auth)):
        raise Stop("Sub-Store HTTPS 配置、证书或认证文件不完整。")
    # Keep the registered hostname, port, allowlist, certificate and password.
    domain=entry["domain"]
    p=entry["port"]
    before=conf.read_bytes()
    ipv6_note=""
    use_ipv4=ipv4_enabled(state) if state is not None else True
    if ipv6 is None:
        use_ipv6,ipv6_note=store_admin_ipv6_ready(state,domain,existing_conf=before,network=entry.get("network"))
    else:
        use_ipv6=bool(ipv6) and not entry.get("network")
    if not restore:
        if not use_ipv4 and not use_ipv6:
            raise Stop(ipv6_note or "纯 IPv6 主机尚未满足管理入口的 IPv6 与 AAAA 条件，已保留原配置。")
        check_store_admin_prereqs(nginx)
    desired=store_admin_config(domain,p,entry.get("network"),sub["port"],chain,key,auth,ipv6=use_ipv6,ipv4=use_ipv4).encode()
    if restore:
        if not backup.is_file():
            raise Stop("此入口没有可用的专项修复前配置。")
        target=backup.read_bytes()
        restored_ipv6=bool(re.search(br"(?m)^\s*listen\s+\[::\]:",target)) and not entry.get("network")
    else:
        target=desired
        restored_ipv6=use_ipv6
        if before!=target and not backup.exists():
            atomic(backup,before)

    def run_probe():
        password=private_record(STORE_ADMIN_PASSWORD)
        pwd=password.strip() if password else None
        for attempt in range(12):
            try:
                return store_admin_https_probe(domain,p,sub,pwd,nginx=nginx,chain=chain,key=key,positive_share=True)
            except (Stop,OSError,http.client.HTTPException):
                if attempt==11:
                    raise
                time.sleep(.25)

    def report_probe(info,upgraded,unmanaged,unchanged=False):
        if ipv6_note:
            print(ipv6_note)
        if upgraded:
            print("已为受管旧自建来源补齐 Naive 转换（原缓存策略保留）：",",".join(upgraded))
        if unmanaged:
            print("已跳过非 ViaZen 受管或自定义同名来源：",",".join(unmanaged))
        if info.get("prior_probe_remnants"):
            print("提示：检测到历史中断遗留的临时探针项（未自动删除）：",",".join(info["prior_probe_remnants"]))
        if info["auth_mode"]=="ephemeral-loopback-probe":
            print("分层自检：正式入口未认证隔离与有效正向分享（含临时数据清理回读）已通过；因首次明文密码已清理，前端复制补丁经临时受控回环探针复验（正式认证文件未修改）。此探针不替代用户真实后台口令、真实公网入口可达性与真实浏览器复制按钮交互验收。")
        elif info["live_auth_frontend_verified"]:
            print("分层自检：正式入口认证、前端复制补丁、隔离规则与有效正向分享（含临时数据清理回读）已通过；公网直连与真实浏览器交互仍须在目标网络单独验收。")
        else:
            print("注意：未取得首次明文密码与受控复验上下文，正式后台已认证前端补丁未复验。")
        if unchanged:
            print("Sub-Store HTTPS 已处于目标配置并完成本轮分层自检。")
        else:
            print("Sub-Store HTTPS 官方分享修复已应用并通过本轮分层自检。")

    state_before=json.loads(json.dumps(state)) if state is not None else None
    guard_changed=False
    state_saved=False

    def sync_state_and_guard(target_ipv6):
        nonlocal guard_changed,state_saved
        if state_before is None:
            return
        before_listen_v6=bool(re.search(br"(?m)^\s*listen\s+\[::\]:",before))
        before_state_v6=bool(state_before.get("store_admin",{}).get("ipv6"))
        if before_listen_v6==target_ipv6 and before_state_v6==target_ipv6:
            return
        updated={**state_before,"store_admin":{**entry,"ipv6":bool(target_ipv6)}}
        guard_changed=True
        refresh_guard(updated)
        state_saved=True
        save(updated)

    def rollback_state_and_guard():
        if state_saved:
            try: save(state_before)
            finally:
                if guard_changed:
                    refresh_guard(state_before)
        elif guard_changed:
            refresh_guard(state_before)

    if restore:
        try:
            if before!=target:
                atomic(conf,target)
                operation([nginx,"-t","-c",conf],name="核验回退前配置")
                operation(["systemctl","reload",STORE_ADMIN_SERVICE])
            with store_share_runtime(sub,restore=True):
                readiness({"host":domain},p,leaf=chain)
                sync_state_and_guard(restored_ipv6)
        except (Stop,OSError,ValueError,http.client.HTTPException,KeyboardInterrupt):
            try:
                if before!=target:
                    atomic(conf,before)
                    operation(["systemctl","reload",STORE_ADMIN_SERVICE])
            finally:
                rollback_state_and_guard()
            raise
        print("已恢复修复前的 Sub-Store 入口。")
        return

    auth_before=file_sha(auth)
    conf_changed=before!=target
    with store_share_runtime(sub):
        try:
            if conf_changed:
                atomic(conf,target)
                operation([nginx,"-t","-c",conf],name="核验修订后的管理与分享配置")
                operation(["systemctl","reload",STORE_ADMIN_SERVICE])
            info=run_probe()
            if file_sha(auth)!=auth_before:
                raise Stop("修复过程中认证文件发生意外变更，已触发整体回退。")
            sync_state_and_guard(use_ipv6)
            upgraded,_,unmanaged=upgrade_substore_sources(SubStore(sub),sub)
        except (Stop,OSError,ValueError,http.client.HTTPException,KeyboardInterrupt):
            try:
                if conf_changed:
                    atomic(conf,before)
                    operation(["systemctl","reload",STORE_ADMIN_SERVICE])
            finally:
                rollback_state_and_guard()
            raise
    report_probe(info,upgraded,unmanaged,unchanged=not conf_changed)


def substore_admin(state, sub, *, plan=None, dns_token=""):
    if state.get("store_admin"):
        entry=state["store_admin"]
        if plan is not None:
            raise Stop("Sub-Store HTTPS 已登记但服务未就绪。请从菜单 05 核对或关闭后继续。")
        print(f"Sub-Store HTTPS 入口 https://{url_host(entry['domain'])}:{entry['port']}/，接入信息见菜单 05 → 6。")
        choice=menu_choice("1 应用或验证官方分享修复；2 回退分享修复；3 关闭 HTTPS 管理入口；0 返回",range(4),0)
        if choice in ("1","2"):
            repair_store_admin(entry,sub,restore=choice=="2",state=state)
        elif choice=="3" and confirm("关闭 Sub-Store HTTPS 管理入口（保留 SSH 和正式聚合订阅）"):
            operation(["systemctl","disable","--now",STORE_ADMIN_SERVICE])
            updated={**state}
            updated.pop("store_admin")
            refresh_guard(updated)
            save(updated)
            (Path("/etc/viazen-store-auth")/"users").unlink(missing_ok=True)
            STORE_ADMIN_PASSWORD.unlink(missing_ok=True)
        return
    if state.get("staged") or not sub.get("owned") or not all(active(service) for service in (
            "viazen-substore.service","viazen-substore-guard.service","viazen-guard.service")):
        raise Stop("需要本机受管的 Sub-Store 和隔离服务健康运行，且无待恢复节点。请保留 SSH 管理。")
    if active(STORE_ADMIN_SERVICE):
        raise Stop("发现未登记的 Sub-Store 后台服务。请先核对本机服务，避免覆盖。")
    substore_health(sub)
    backend=sub["port"]
    firewall_conflict()
    zone=state.get("zone","")
    domain=store_admin_host(state)
    protect_domain(domain)
    if zone and domain==sub.get("publication",{}).get("domain"):
        raise Stop("Sub-Store 管理域名与已有入口冲突。请保留 SSH 管理。")
    used=used_ports()|firewall_protected(state,listeners())
    used.update(state["plan"].values())
    for rule in state.get("port_rules",{}).values():
        used.update(rule["allowed"]+rule["closed"])
    automatic=plan is not None
    use_ipv4=ipv4_enabled(state)
    plan=plan or store_admin_choice(used,pure_ipv6=not use_ipv4)
    if not plan:
        return
    p,network=plan["port"],plan["network"]
    if p in used:
        raise Stop("所选端口已占用或保留。")
    dual,ipv6_note=store_admin_ipv6_ready(state,domain,network=network)
    if ipv6_note:
        print(ipv6_note)
    if not use_ipv4 and not dual:
        raise Stop(ipv6_note or "纯 IPv6 主机尚未满足管理入口的 IPv6 与 AAAA 条件，已拒绝仅以 IPv4 方式启动。")
    if zone:
        expected_addrs=selected_addresses(state) if (dual or not use_ipv4) else (state["address"],)
        expected_msg="AAAA 记录" if not use_ipv4 else ("A/AAAA 记录" if dual else "灰云 A 记录")
        print(f"请核对{expected_msg} {domain} → {', '.join(expected_addrs)}。")
        verify_direct_dns(domain,expected_addrs,wait=automatic)
    access=f"仅允许 {network}（IPv4）" if network else ("允许公网 IPv6，需独立密码" if not use_ipv4 else ("允许公网 IPv4/IPv6，需独立密码" if dual else "允许公网 IPv4，需独立密码"))
    if not automatic and not confirm(f"启用 https://{url_host(domain)}:{p}/，{access}，如缺失将安装 Nginx"):
        return
    nginx=ensure_nginx()
    check_store_admin_prereqs(nginx)
    blob,source=certificate_material([domain],"store-admin",dns_token=dns_token,
                                     email_hint=state.get("wizard",{}).get("email","") if automatic else "",
                                     automatic=automatic,ipv6=dual)
    if p in used_ports():
        raise Stop("HTTPS 端口现已占用。未启动管理入口。")
    location=BASE/"substore-admin"
    chain,key,conf=(location/n for n in ("fullchain.pem","privkey.pem","nginx.conf"))
    atomic(chain,blob[0]); atomic(key,blob[1])
    password,auth=nginx_auth(Path("/etc/viazen-store-auth"),"viazen-store")
    atomic(conf,store_admin_config(domain,p,network,backend,chain,key,auth,ipv6=dual,ipv4=use_ipv4))
    wrote_secret=False
    try:
        operation([nginx,"-t","-c",conf])
        with store_share_runtime(sub):
            substore_unit(STORE_ADMIN_SERVICE,f"""[Unit]
Description=ViaZen authenticated Sub-Store HTTPS management
BindsTo=viazen-substore.service viazen-substore-guard.service viazen-guard.service
After=viazen-substore.service viazen-substore-guard.service viazen-guard.service
PartOf=viazen-substore.service
[Service]
ExecStart={nginx} -c {conf} -g 'daemon off;'
ExecReload={nginx} -c {conf} -s reload
Restart=on-failure
NoNewPrivileges=yes
PrivateTmp=yes
ProtectHome=yes
[Install]
WantedBy=multi-user.target
""")
            operation(["systemctl","daemon-reload"])
            operation(["systemctl","enable","--now",STORE_ADMIN_SERVICE])
            for attempt in range(12):
                try:
                    readiness({"host":domain},p,leaf=chain)
                    break
                except (Stop,OSError):
                    if attempt==11:
                        raise
                    time.sleep(.25)
            store_admin_https_probe(domain,p,sub,password,nginx=nginx,chain=chain,key=key,positive_share=True)
            bind_certificate(source,chain,key,STORE_ADMIN_SERVICE,domain,p)
            secret_dir=STORE_ADMIN_PASSWORD.parent
            if secret_dir.is_symlink() or (secret_dir.exists() and
                    (secret_dir.stat().st_uid!=0 or secret_dir.stat().st_mode&0o077)):
                raise Stop("Sub-Store 初始凭据目录权限不安全。")
            atomic(STORE_ADMIN_PASSWORD,password+"\n")
            wrote_secret=True
            entry={"domain":domain,"port":p,"network":network,"certificate_source":source,"ipv6":bool(dual)}
            updated={**state,"store_admin":entry}
            refresh_guard(updated)
            save(updated)
    except (Stop,OSError,ValueError,http.client.HTTPException,KeyboardInterrupt):
        if wrote_secret:
            STORE_ADMIN_PASSWORD.unlink(missing_ok=True)
        operation(["systemctl","disable","--now",STORE_ADMIN_SERVICE],check=False)
        refresh_guard(state)
        raise
    print(f"Sub-Store HTTPS 入口 https://{url_host(domain)}:{p}/，独立账号 viazen-store。")
    print("首次密码从菜单 05 → 6 单独读取，重启后临时记录清除。请核对云安全组中此 TCP 端口的来源范围。")


def store_admin_url(entry,sub):
    # The pinned frontend supports a per-origin startup timeout in milliseconds.
    query=urllib.parse.urlencode({"magicpath":sub["prefix"],"timeout":10000})
    origin=f"https://{url_host(entry['domain'])}:{entry['port']}"
    return f"{origin}/?{query}"


def show_store_admin(entry,sub):
    print("Sub-Store HTTPS 后台",store_admin_url(entry,sub))
    print("在来源或集合中点复制或分享，创建官方分享后复制订阅地址或扫描二维码。")
    print("请选择自动生成的 Token；短于 21 字符的自定义 Token 不支持公开下载。")
    print("Clash Verge / Clash Meta for Android / ProjectClash 可直接导入官方分享（自动附带完整分流）；正式聚合通用 Mihomo 链接与客户端专用格式见 05 → 11。")


def substore_web_diagnostics(sub):
    import concurrent.futures
    from html.parser import HTMLParser

    class Assets(HTMLParser):
        def __init__(self):
            super().__init__()
            self.paths=[]
            self.manifests=[]

        def handle_starttag(self,tag,attrs):
            values=dict(attrs)
            if tag=="link" and values.get("rel")=="manifest" and values.get("href"):
                self.manifests.append((values.get("href"),values.get("crossorigin","")))
                return
            path=values.get("src") if tag=="script" else values.get("href") if tag=="link" and values.get("rel")=="stylesheet" else None
            if path:
                parsed=urllib.parse.urlsplit(path)
                if not parsed.scheme and not parsed.netloc and not parsed.query and re.fullmatch(r"/?(?:[\w.-]+/)*[\w.-]+\.(?:js|css)",parsed.path):
                    self.paths.append("/"+parsed.path.lstrip("/"))

    st=current() if STATE.exists() else {}
    entry=st.get("store_admin")
    password=private_record(STORE_ADMIN_PASSWORD) if entry else None
    if entry and password:
        auth="Basic "+base64.b64encode(("viazen-store:"+password.strip()).encode()).decode()
        secure=True
        domain,p=entry["domain"],entry["port"]
        print("【一、本机回环检查（127.0.0.1）】使用现有私密凭据测量 HTTPS 代理，凭据不会显示。")
    else:
        auth=""
        secure=False
        domain,p="127.0.0.1",sub["port"]
        print("【一、本机回环检查（127.0.0.1）】测量原始回环后台（HTTPS 代理需有效的首次凭据才能用同一方式认证测量）。")

    def probe(label,path,*,use_auth=True,quiet=False):
        started=time.monotonic()
        with socket.create_connection(("127.0.0.1",p),timeout=8) as raw:
            connected=time.monotonic()
            channel=ssl.create_default_context().wrap_socket(raw,server_hostname=domain) if secure else raw
            with channel:
                secured=time.monotonic()
                request=f"GET {path} HTTP/1.1\r\nHost: {url_host(domain)}:{p}\r\nConnection: close\r\n"
                if auth and use_auth:
                    request+=f"Authorization: {auth}\r\n"
                channel.sendall((request+"\r\n").encode("ascii"))
                with contextlib.closing(http.client.HTTPResponse(channel)) as response:
                    response.begin()
                    first_byte=time.monotonic()
                    data=response.read(4*1024**2+1)
                    end=time.monotonic()
                    if len(data)>4*1024**2:
                        raise Stop("网页诊断响应超过大小限制。")
                    if not quiet:
                        print(f"  {label} HTTP {response.status} · TCP {(connected-started)*1000:.0f} ms · "
                              f"TLS {(secured-connected)*1000:.0f} ms · 响应头 {(first_byte-secured)*1000:.0f} ms · "
                              f"正文 {(end-first_byte)*1000:.0f} ms · {len(data)} B")
                    return response.status,data

    if secure:
        print("  独立 TLS ALPN 协商",store_admin_alpn(domain,p),"· 下列资源探针实际使用 HTTP/1.1。")
    html_status,html_bytes=probe("Document (/)","/")
    html_text=html_bytes.decode("utf-8","replace")
    parser=Assets()
    parser.feed(html_text)
    if parser.manifests:
        ok_cred=all(c=="use-credentials" for _,c in parser.manifests)
        print(f"  Manifest 标签检查：{len(parser.manifests)} 项 · crossorigin=use-credentials {'通过' if ok_cred else '缺失（Chrome 可能触发 401）'}")
        for mhref,_ in parser.manifests:
            mpath="/"+mhref.lstrip("/")
            if mpath not in {"/manifests.json","/manifest.webmanifest"}:
                print("  [提示] 忽略非固定上游 Manifest 路径。")
                continue
            probe(f"Manifest（已认证 {mpath}）",mpath)
            if secure:
                st_unauth,_=probe(f"Manifest（匿名隔离检查 {mpath}）",mpath,use_auth=False)
                if st_unauth!=401:
                    print(c_text(f"  [警告] 匿名访问 {mpath} 返回 HTTP {st_unauth}（预期 401）","yellow"))
    sw_status,_=probe("Service Worker (/sw.js，预期 404 禁用离线预缓存)","/sw.js")
    dynamic_chunks=[]
    for path in dict.fromkeys(parser.paths):
        st_a,data_a=probe(f"静态入口 {path}",path)
        if path=="/index.js" and st_a==200:
            found=re.findall(r'"((?:chunks|css)/[A-Za-z0-9._-]+\.(?:js|css))"',data_a.decode("utf-8","replace"))
            dynamic_chunks.extend("/"+f.lstrip("/") for f in found)
    all_chunks=list(dict.fromkeys(dynamic_chunks))
    if all_chunks:
        print(f"  从 index.js 解析到 {len(all_chunks)} 个浏览器运行依赖 chunk/CSS，开始 6 并发压测：")
        burst_paths=[*all_chunks,f"/{sub['prefix']}/api/utils/env",f"/{sub['prefix']}/api/subs"]
        counts={}
        errs=[]
        def one(pth):
            try:
                st_c,body_c=probe(pth,pth,quiet=True)
                return pth,st_c,len(body_c),""
            except (OSError,http.client.HTTPException,ssl.SSLError) as exc:
                return pth,0,0,str(exc)
        with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
            for pth,st_c,sz,err in pool.map(one,burst_paths):
                counts[st_c]=counts.get(st_c,0)+1
                if err or st_c!=200:
                    label="/api/"+pth.split("/api/",1)[1] if "/api/" in pth else pth
                    errs.append(f"{label} -> HTTP {st_c} {err}".strip())
        summary="，".join(f"HTTP {k}: {v}" for k,v in sorted(counts.items()))
        print(f"  并发加载结果（{len(burst_paths)} 项，6 并发）：{summary}")
        if errs:
            for item in errs[:6]:
                print(c_text("  [异常] "+item,"red"))
    st_env,env_body=probe("初始化 API (/api/utils/env)",f"/{sub['prefix']}/api/utils/env")
    if st_env==200:
        try:
            check_store_browser_environment(env_body)
            print(c_text("  [通过] /api/utils/env 返回有效官方环境 JSON（自动 magicpath 就绪）","green"))
        except Stop as exc:
            print(c_text(f"  [异常] {exc}","red"))
    probe("来源列表 API (/api/subs)",f"/{sub['prefix']}/api/subs")
    nginx_proxy_dir=Path("/var/lib/nginx/proxy")
    if nginx_proxy_dir.exists():
        try:
            www_uid=pwd.getpwnam("www-data").pw_uid
            proxy_uid=nginx_proxy_dir.stat().st_uid
            if proxy_uid!=www_uid:
                owner_name=pwd.getpwuid(proxy_uid).pw_name
                print(c_text(f"  [异常] /var/lib/nginx/proxy 属主为 {owner_name}（应为 www-data），"
                             "跨国传输大 JS 时可能触发 HTTP/2 断流白屏！请执行升级或重建聚合/桥接配置。","red"))
            else:
                print(c_text("  [通过] /var/lib/nginx/proxy 属主与 www-data 一致","green"))
        except (KeyError,OSError):
            pass
    for aux_name,aux_conf in (("viazen-aggregate",BASE/"aggregate"/"nginx.conf"),
                              ("viazen-substore-bridge",BASE/"substore-bridge"/"nginx.conf")):
        if aux_conf.is_file() and not aux_conf.is_symlink():
            if not re.search(r"(?m)^\s*user\s+www-data\s*;",aux_conf.read_text(errors="ignore")):
                print(c_text(f"  [异常] {aux_name} 配置缺少 user www-data;，重启后可能改写 /var/lib/nginx/proxy 属主为 nobody！","red"))

    # Part 2: Server-side public IP / SNI check (clearly separated from loopback & external user path)
    if entry:
        pub_addr=st.get("address","")
        print(f"\n【二、服务端本机公网地址直连检查（{pub_addr or domain}:{entry['port']}）】")
        if pub_addr:
            try:
                started_p=time.monotonic()
                with socket.create_connection((pub_addr,entry["port"]),timeout=6) as praw:
                    c_p=time.monotonic()
                    pctx=ssl.create_default_context()
                    pctx.set_alpn_protocols(["h2","http/1.1"])
                    with pctx.wrap_socket(praw,server_hostname=entry["domain"]) as pconn:
                        s_p=time.monotonic()
                        pproto=pconn.selected_alpn_protocol() or "http/1.1"
                        ptls=pconn.version() or ""
                with socket.create_connection((pub_addr,entry["port"]),timeout=6) as praw2:
                    with ssl.create_default_context().wrap_socket(praw2,server_hostname=entry["domain"]) as pconn2:
                        req=f"HEAD / HTTP/1.1\r\nHost: {url_host(entry['domain'])}:{entry['port']}\r\nConnection: close\r\n"
                        pconn2.sendall((req+"\r\n").encode("ascii"))
                        with contextlib.closing(http.client.HTTPResponse(pconn2,method="HEAD")) as resp:
                            resp.begin()
                            print(f"  公网地址 {pub_addr}:{entry['port']} 匿名 HEAD -> HTTP {resp.status}（预期 401）· "
                                  f"{ptls}/{pproto} · TCP {(c_p-started_p)*1000:.0f} ms · TLS {(s_p-c_p)*1000:.0f} ms")
            except (OSError,ssl.SSLError,http.client.HTTPException) as exc:
                print(c_text(f"  [提示] 本机访问公网地址 {pub_addr}:{entry['port']} 未完成（云厂商 NAT/回环路由限制或监听异常）：{exc}","yellow"))
    print("\n【三、诊断边界说明】")
    print("  1) 上述第 1 项为服务端本机回环检查，第 2 项为服务端本机公网 IP 检查，均不代表用户家庭宽带/旁路由/ISP 路径。")
    print("  2) 若服务端回环、公网 IP 与手机热点均正常，而家庭网络出现 ERR_CONNECTION_CLOSED 或 curl (35)，")
    print("     请区分应用与外部网络路径异常。以上结果无法确定具体阻断位置。")


_FED_THREAD_LOCK = threading.RLock()
_FED_RECONCILE_LOCK = threading.Lock()


@contextlib.contextmanager
def fed_lock():
    BASE.mkdir(mode=0o700, exist_ok=True)
    with _FED_THREAD_LOCK:
        fd = os.open(FED_LOCK, os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            yield
        finally:
            try:
                fcntl.flock(fd, fcntl.LOCK_UN)
            finally:
                os.close(fd)


@contextlib.contextmanager
def fed_reconcile_lock():
    BASE.mkdir(mode=0o700, exist_ok=True)
    with _FED_RECONCILE_LOCK:
        fd = os.open(BASE / "fed-reconcile.lock", os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            yield
        finally:
            try:
                fcntl.flock(fd, fcntl.LOCK_UN)
            finally:
                os.close(fd)


def fed_nginx_port():
    path = FEDSTATE if FEDSTATE != Path("/etc/viazen/federation.json") else BASE / "federation.json"
    try:
        if not path.is_file() or path.is_symlink():
            return None
        data = json.loads(path.read_text())
        p = data.get("local_port")
        if (type(p) is int and 1024 <= p <= 65535 and data.get("group_id") and
                data.get("schema") == FED_SCHEMA and data.get("self_id") in data.get("members", {}) and
                not data.get("superseded_rev")):
            return p
    except (OSError, ValueError, TypeError, AttributeError):
        return None
    return None


def fed_validate_url(url, purpose="endpoint", *, with_addresses=False, resolve=True):
    if not isinstance(url, str) or not url or len(url) > 2048:
        raise Stop("联合聚合 URL 为空或超出长度限制。")
    try:
        parsed = urllib.parse.urlsplit(url.strip())
    except ValueError:
        raise Stop("联合聚合 URL 格式无效。") from None
    if (parsed.scheme != "https" or not parsed.hostname or parsed.username or
            parsed.password or parsed.fragment):
        raise Stop("联合聚合仅允许无凭据、无锚点的 HTTPS 地址。")
    try:
        p = 443 if parsed.port is None else parsed.port
    except ValueError:
        raise Stop("联合聚合 URL 端口无效。") from None
    if not 1 <= p <= 65535:
        raise Stop("联合聚合 URL 端口超出范围。")
    host_name = parsed.hostname.lower()
    if purpose == "endpoint":
        if parsed.path not in ("", "/") or parsed.query:
            raise Stop("联合聚合节点入口 URL 不得包含额外路径或查询参数。")
    elif purpose == "native_sub":
        if not parsed.path or parsed.path == "/":
            raise Stop("成员原生订阅 URL 缺少有效路径。")
        lower_path = urllib.parse.unquote(parsed.path).lower()
        for forbidden in ("/download/collection/", "/share/col/", "/_viazen_fed/", "/api/"):
            if forbidden in lower_path:
                raise Stop("禁止循环聚合：成员来源必须使用原生 S-UI 订阅，禁止指向集合或联合接口。")
    else:
        raise Stop("未知 URL 校验用途。")
    clean_url = f"https://{url_host(host_name)}:{p}" if purpose == "endpoint" else url.strip()
    if not resolve:
        return clean_url
    literal = ip_identity(host_name)
    if literal is not None:
        ips = [literal]
    else:
        resolved = dns_addresses(host_name)
        if not resolved and FED_ALLOW_LOOPBACK and host_name == "localhost":
            resolved = ["127.0.0.1"]
        if not resolved:
            raise Stop(f"无法解析联合聚合地址 {host_name}。")
        ips = [ipaddress.ip_address(item) for item in resolved]
    blocked_nets = tuple(map(ipaddress.ip_network, BOUNDARY))
    for ip_obj in ips:
        if FED_ALLOW_LOOPBACK and ip_obj.is_loopback:
            continue
        if not ip_obj.is_global or ip_obj.is_multicast or any(ip_obj in net for net in blocked_nets):
            raise Stop(f"联合聚合地址 {host_name} 解析到非公网或受限网段，已拒绝（SSRF 防护）。")
    return (clean_url, tuple(sorted(map(str, ips)))) if with_addresses else clean_url


def fed_keypair():
    private = subprocess.run(
        ["openssl", "genpkey", "-algorithm", "ED25519", "-outform", "DER"],
        check=True, capture_output=True, timeout=5,
    ).stdout
    public = subprocess.run(
        ["openssl", "pkey", "-inform", "DER", "-pubout", "-outform", "DER"],
        input=private, check=True, capture_output=True, timeout=5,
    ).stdout
    return hashlib.sha256(public).hexdigest(), public.hex(), private.hex()


def fed_ed25519(key, message, signature=None):
    # pkeyutl needs a seekable input for the Ed25519 one-shot operation.
    with tempfile.TemporaryDirectory(prefix="viazen-fed-") as folder:
        root = Path(folder)
        keyfile, body = root / "key", root / "body"
        with os.fdopen(os.open(keyfile, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as stream:
            stream.write(bytes.fromhex(key))
        body.write_bytes(message)
        args = ["openssl", "pkeyutl", "-rawin", "-keyform", "DER",
                "-inkey", str(keyfile), "-in", str(body)]
        if signature is None:
            return subprocess.run(args + ["-sign"], check=True, capture_output=True, timeout=5).stdout.hex()
        sigfile = root / "signature"
        sigfile.write_bytes(bytes.fromhex(signature))
        return subprocess.run(
            args + ["-verify", "-pubin", "-sigfile", str(sigfile)],
            capture_output=True, timeout=5,
        ).returncode == 0


def fed_public_key_matches(mid, key):
    return (isinstance(key, str) and re.fullmatch(r"302a300506032b6570032100[a-f0-9]{64}", key)
            and hashlib.sha256(bytes.fromhex(key)).hexdigest() == mid)


@functools.lru_cache(maxsize=256)
def fed_verify_member_proof(key, message, signature):
    return fed_ed25519(key, message, signature)


def fed_member_message(gid, row):
    fields = ("member_id", "verify_key", "label", "endpoint", "joined_at", "updated_at", "rev")
    data = [gid, *(row[k] for k in fields)]
    return b"ViaZen/federation-member/2\n" + json.dumps(data, separators=(",", ":"), ensure_ascii=True).encode()


def fed_validate_member(gid, mid, row, *, verify=True):
    if (not isinstance(mid, str) or not re.fullmatch(r"[a-f0-9]{64}", mid) or
            not isinstance(row, dict) or row.get("member_id") != mid):
        raise Stop("联合聚合成员标识格式无效。")
    label = str(row.get("label") or "").strip().lower()
    if not label or not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,30}", label):
        raise Stop(f"联合聚合成员标签无效：{label!r}")
    key, signature = row.get("verify_key"), row.get("proof")
    if not fed_public_key_matches(mid, key) or not re.fullmatch(r"[a-f0-9]{128}", str(signature or "")):
        raise Stop(f"联合聚合成员 {label} 缺少合规公钥或签名。")
    endpoint = fed_validate_url(row.get("endpoint", ""), purpose="endpoint", resolve=False)
    joined_at, updated_at, rev = (row.get(k) for k in ("joined_at", "updated_at", "rev"))
    if any(type(value) is not int or not 1 <= value <= 2**53-1 for value in (joined_at, updated_at, rev)):
        raise Stop(f"联合聚合成员 {label} 版本或时间戳无效。")
    member = {
        "member_id": mid,
        "label": label,
        "endpoint": endpoint,
        "verify_key": key,
        "proof": signature,
        "joined_at": joined_at,
        "updated_at": updated_at,
        "rev": rev,
    }
    if verify and not fed_verify_member_proof(key, fed_member_message(gid, member), signature):
        raise Stop("联合聚合成员资料签名无效。")
    return member


def fed_validate_state(data, *, validate_urls=True):
    if not isinstance(data, dict) or data.get("schema") != FED_SCHEMA:
        raise Stop("联合聚合状态不属于本版认证协议。旧 RC.6 联合身份需要重新授权。")
    gid = data.get("group_id")
    if not isinstance(gid, str) or not re.fullmatch(r"[a-f0-9]{16,64}", gid):
        raise Stop("联合聚合组 ID 无效。")
    gname = str(data.get("group_name") or "viazen-mesh").strip()
    if not gname or len(gname) > 48 or re.search(r"[\x00-\x1f\x7f]", gname):
        raise Stop("联合聚合组名称无效。")
    members_in = data.get("members")
    removed_in = data.get("removed")
    invites_in = data.get("invites", {})
    aliases_in = data.get("legacy_aliases", {})
    if not isinstance(members_in, dict) or not isinstance(removed_in, dict) or not isinstance(invites_in, dict) or not isinstance(aliases_in, dict):
        raise Stop("联合聚合状态字段类型无效。")
    if (len(members_in) > FED_MAX_MEMBERS or len(removed_in) > FED_MAX_REMOVED or
            len(invites_in) > FED_MAX_INVITES or len(aliases_in) > FED_MAX_MEMBERS):
        raise Stop("联合聚合状态记录数超出安全上限。")
    members = {}
    for mid, row in members_in.items():
        members[mid] = fed_validate_member(gid, mid, row, verify=validate_urls)
    removed = {}
    for mid, row in removed_in.items():
        if (not isinstance(mid, str) or not re.fullmatch(r"[a-f0-9]{64}", mid) or not isinstance(row, dict) or
                not re.fullmatch(r"[a-f0-9]{64}", str(row.get("removed_by"))) or
                type(row.get("removed_at")) is not int or not 1 <= row["removed_at"] <= 2**53-1):
            raise Stop("联合聚合移除墓碑记录无效。")
        removed[mid] = {
            "removed_at": row["removed_at"],
            "removed_by": row["removed_by"],
            "reason": str(row.get("reason") or "permanent-removal")[:128],
        }
    invites = {}
    for iid, row in invites_in.items():
        if not isinstance(iid, str) or not re.fullmatch(r"[a-f0-9]{12,64}", iid) or not isinstance(row, dict):
            raise Stop("联合聚合邀请记录无效。")
        shash = row.get("secret_hash", "")
        if not isinstance(shash, str) or not re.fullmatch(r"[a-f0-9]{64}", shash):
            raise Stop("联合聚合邀请摘要格式无效。")
        invites[iid] = {
            "invite_id": iid,
            "secret_hash": shash,
            "created_by": str(row.get("created_by") or ""),
            "created_at": int(row.get("created_at", 0)),
            "expires_at": int(row.get("expires_at", 0)),
            "used_by": str(row["used_by"]) if row.get("used_by") else None,
            "used_at": int(row["used_at"]) if row.get("used_at") else None,
            "revoked": bool(row.get("revoked", False)),
        }
    aliases = {}
    versions = data.get("alias_versions", {})
    if not isinstance(versions, dict) or versions.keys() - aliases_in.keys():
        raise Stop("联合组合版本不一致。")
    for aname, labels in aliases_in.items():
        if type(versions.get(aname, 1)) is not int or not 1 <= versions.get(aname, 1) <= 2**53-1:
            raise Stop("联合组合版本无效。")
        if (not SUB_SLUG.fullmatch(str(aname)) or aname == "viazen-all" or not isinstance(labels, list) or
                not 2 <= len(labels) <= FED_MAX_MEMBERS or not all(isinstance(x, str) and re.fullmatch(r"[a-f0-9]{64}", x) for x in labels)):
            raise Stop("联合聚合保留集合别名配置无效。")
        aliases[aname] = list(dict.fromkeys(labels))
    out = {
        "schema": FED_SCHEMA,
        "group_id": gid,
        "group_name": gname,
        "members": members,
        "removed": removed,
        "invites": invites,
        "legacy_aliases": aliases,
        "alias_versions": dict(versions),
    }
    if "self_id" in data:
        sid = data["self_id"]
        if not isinstance(sid, str) or not re.fullmatch(r"[a-f0-9]{64}", sid):
            raise Stop("本机联合聚合身份标识无效。")
        out["self_id"] = sid
    if "sign_key" in data:
        key = data["sign_key"]
        if not isinstance(key, str) or not re.fullmatch(r"302e020100300506032b657004220420[a-f0-9]{64}", key):
            raise Stop("联合聚合本机私钥格式无效。")
        out["sign_key"] = key
    if "native_sub_url" in data:
        out["native_sub_url"] = fed_validate_url(data["native_sub_url"], purpose="native_sub", resolve=False)
    if "local_port" in data:
        lp = data["local_port"]
        if type(lp) is not int or not 1024 <= lp <= 65535:
            raise Stop("联合聚合本机回环监听端口无效。")
        out["local_port"] = lp
    for rev_field in ("local_rev", "superseded_rev"):
        if rev_field in data and data[rev_field] is not None:
            rv = data[rev_field]
            if type(rv) is not int or not 1 <= rv <= 2**53 - 1:
                raise Stop("联合聚合本机实例代次无效。")
            out[rev_field] = rv
    if isinstance(data.get("peer_health"), dict):
        out["peer_health"] = {mid: data["peer_health"][mid] for mid in members if mid in data["peer_health"]}
    return out


def fed_load(*, validate_urls=False):
    if not FEDSTATE.is_file():
        return None
    raw = json.loads(FEDSTATE.read_text())
    return fed_validate_state(raw, validate_urls=validate_urls)


def fed_save(state):
    checked = fed_validate_state(state, validate_urls=False)
    if not {"self_id", "sign_key", "local_port", "native_sub_url"}.issubset(checked):
        raise Stop("缺少本机联合身份或入口，未写入状态。")
    if len(json.dumps(fed_sync_view(checked), ensure_ascii=False).encode()) > FED_MAX_BODY - 1024:
        raise Stop("联合聚合状态已达同步容量上限，未写入变更。")
    atomic(FEDSTATE, json.dumps(checked, ensure_ascii=False, indent=2) + "\n", 0o600)


def fed_sync_view(state):
    return {
        "schema": FED_SCHEMA,
        "group_id": state["group_id"],
        "group_name": state.get("group_name", "viazen-mesh"),
        "members": {mid: fed_validate_member(state["group_id"], mid, row, verify=False)
                    for mid, row in sorted(state.get("members", {}).items())},
        "removed": {k: dict(v) for k, v in sorted(state.get("removed", {}).items())},
        "legacy_aliases": {k: list(v) for k, v in sorted(state.get("legacy_aliases", {}).items())},
        "alias_versions": dict(state.get("alias_versions", {})),
    }


def fed_member_slugs(state):
    used = {"all"}
    mapping = {}
    ordered = sorted(
        state.get("members", {}).values(),
        key=lambda m: (int(m.get("joined_at", 0)), str(m.get("member_id", ""))),
    )
    for m in ordered:
        mid = m["member_id"]
        base = re.sub(r"[^a-z0-9-]", "-", str(m.get("label", "node")).lower()).strip("-") or "node"
        slug = base
        if slug in used:
            slug = f"{base}-{mid[-4:].lower()}"
        idx = 2
        while slug in used:
            slug = f"{base}-{idx}"
            idx += 1
        used.add(slug)
        mapping[mid] = slug
    return mapping


def fed_merge_state(local, remote):
    if local.get("group_id") != remote.get("group_id"):
        raise Stop("联合聚合组标识不匹配，拒绝合并。")
    before_json = json.dumps(fed_sync_view(local), sort_keys=True, ensure_ascii=False)
    merged_removed = {}
    for src in (local.get("removed") or {}, remote.get("removed") or {}):
        for mid, row in src.items():
            prev = merged_removed.get(mid)
            order = lambda item: (item["removed_at"], item["removed_by"], item["reason"])
            if prev is None or order(row) < order(prev):
                merged_removed[mid] = dict(row)
    merged_members = {}
    for src in (local.get("members") or {}, remote.get("members") or {}):
        for mid, row in src.items():
            if mid in merged_removed:
                continue
            prev = merged_members.get(mid)
            if prev is None:
                merged_members[mid] = dict(row)
            else:
                k_new = (row["rev"], row["updated_at"], row["proof"])
                k_old = (prev["rev"], prev["updated_at"], prev["proof"])
                if k_new > k_old:
                    merged_members[mid] = dict(row)
    merged_aliases = {k: list(v) for k, v in (local.get("legacy_aliases") or {}).items()}
    versions = dict(local.get("alias_versions", {}))
    for k, v in (remote.get("legacy_aliases") or {}).items():
        rev = remote.get("alias_versions", {}).get(k, 1)
        if k not in merged_aliases or (rev, tuple(v)) > (versions.get(k, 1), tuple(merged_aliases[k])):
            merged_aliases[k] = list(v)
            if rev > 1:
                versions[k] = rev
    merged = {
        **local,
        "schema": FED_SCHEMA,
        "group_id": local["group_id"],
        "group_name": local.get("group_name") or remote.get("group_name") or "viazen-mesh",
        "members": merged_members,
        "removed": merged_removed,
        "legacy_aliases": merged_aliases,
        "alias_versions": versions,
        "peer_health": {mid: rec for mid, rec in local.get("peer_health", {}).items() if mid in merged_members},
    }
    after_json = json.dumps(fed_sync_view(merged), sort_keys=True, ensure_ascii=False)
    return merged, (after_json != before_json)


class _FedNonceCache:
    def __init__(self, ttl=FED_NONCE_TTL, max_items=4096):
        self.ttl = ttl
        self.max_items = max_items
        self._lock = threading.Lock()
        self._seen = {}

    def check_and_record(self, member_id, nonce, now=None):
        now = time.monotonic() if now is None else now
        key = (str(member_id), str(nonce))
        with self._lock:
            cutoff = now - self.ttl
            if len(self._seen) >= self.max_items:
                self._seen = {k: ts for k, ts in self._seen.items() if ts >= cutoff}
            ts = self._seen.get(key)
            if ts is not None and ts >= cutoff:
                return False
            if len(self._seen) >= self.max_items:
                return False
            self._seen[key] = now
            return True


def fed_canonical(method, path, ts, nonce, body_bytes):
    digest = hashlib.sha256(body_bytes).hexdigest()
    return f"ViaZen/federation/2\n{method.upper()}\n{path}\n{ts}\n{nonce}\n{digest}".encode("ascii")


def fed_sign_headers(member_id, sign_key, method, path, body_bytes, *, now=None, nonce=None):
    ts = str(int(time.time() if now is None else now))
    nonce = nonce or secrets.token_hex(16)
    msg = fed_canonical(method, path, ts, nonce, body_bytes)
    sig = fed_ed25519(sign_key, msg)
    return {
        "X-ViaZen-Fed-Member": member_id,
        "X-ViaZen-Fed-TS": ts,
        "X-ViaZen-Fed-Nonce": nonce,
        "X-ViaZen-Fed-Sig": sig,
    }


def fed_verify_request(fed_state, method, path, headers, body_bytes, nonce_cache, *, now=None):
    now = int(time.time() if now is None else now)
    norm = {k.lower(): v for k, v in headers.items()}
    mid = (norm.get("x-viazen-fed-member") or "").strip()
    ts_raw = (norm.get("x-viazen-fed-ts") or "").strip()
    nonce = (norm.get("x-viazen-fed-nonce") or "").strip()
    sig = (norm.get("x-viazen-fed-sig") or "").strip().lower()
    if not mid or not ts_raw or not nonce or not sig:
        return 403, "missing_auth_headers"
    if mid in (fed_state.get("removed") or {}):
        return 403, "member_revoked"
    member = (fed_state.get("members") or {}).get(mid)
    if not member:
        return 403, "unknown_member"
    if not re.fullmatch(r"[0-9]{9,13}", ts_raw):
        return 403, "invalid_timestamp"
    ts = int(ts_raw)
    if abs(now - ts) > FED_SKEW_SECONDS:
        return 403, "stale_timestamp"
    if not re.fullmatch(r"[A-Za-z0-9_-]{16,64}", nonce) or not re.fullmatch(r"[a-f0-9]{128}", sig):
        return 403, "malformed_auth"
    msg = fed_canonical(method, path, ts_raw, nonce, body_bytes)
    if not fed_ed25519(member["verify_key"], msg, sig):
        return 403, "invalid_signature"
    if nonce_cache is not None and not nonce_cache.check_and_record(mid, nonce):
        return 403, "replay_detected"
    return 200, mid


def fed_create_invite(fed_state, *, ttl=FED_INVITE_TTL, now=None):
    now = int(time.time() if now is None else now)
    self_id = fed_state["self_id"]
    if self_id in (fed_state.get("removed") or {}) or self_id not in (fed_state.get("members") or {}):
        raise Stop("当前节点不在有效联合组成员名单中，无法签发邀请。")
    ttl = max(60, min(7200, int(ttl)))
    invites = fed_state["invites"] = {
        iid: row for iid, row in fed_state.get("invites", {}).items() if row["expires_at"] >= now
    }
    if len(invites) >= FED_MAX_INVITES:
        raise Stop("有效邀请数量已达上限，请等待旧邀请过期。")
    invite_id = secrets.token_hex(8)
    secret = secrets.token_urlsafe(32)
    expires_at = now + ttl
    fed_state.setdefault("invites", {})[invite_id] = {
        "invite_id": invite_id,
        "secret_hash": hashlib.sha256(secret.encode("utf-8")).hexdigest(),
        "created_by": self_id,
        "created_at": now,
        "expires_at": expires_at,
        "used_by": None,
        "used_at": None,
        "revoked": False,
    }
    payload = {
        "v": FED_SCHEMA,
        "g": fed_state["group_id"],
        "e": fed_state["members"][self_id]["endpoint"],
        "i": invite_id,
        "k": secret,
        "x": expires_at,
        "a": self_id,
        "p": fed_state["members"][self_id]["verify_key"],
    }
    encoded = base64.urlsafe_b64encode(json.dumps(payload, separators=(",", ":")).encode("utf-8")).decode("ascii").rstrip("=")
    return f"VZFED2.{encoded}", invite_id, expires_at


def fed_parse_invite(token, *, now=None):
    now = int(time.time() if now is None else now)
    if not isinstance(token, str) or len(token) > 4096 or not token.strip().startswith("VZFED2."):
        raise Stop("请使用新版成员签发的 VZFED2 邀请令牌。")
    body = token.strip()[7:]
    try:
        padded = body + "=" * (-len(body) % 4)
        obj = json.loads(base64.urlsafe_b64decode(padded.encode("ascii")).decode("utf-8"))
    except (ValueError, UnicodeError):
        raise Stop("邀请令牌解码失败，请核对是否复制完整。") from None
    if not isinstance(obj, dict) or obj.get("v") != FED_SCHEMA:
        raise Stop("不支持的邀请令牌版本。")
    gid = obj.get("g", "")
    iid = obj.get("i", "")
    secret = obj.get("k", "")
    exp = obj.get("x")
    issuer, verify_key = obj.get("a"), obj.get("p")
    if (not re.fullmatch(r"[a-f0-9]{16,64}", str(gid)) or
            not re.fullmatch(r"[a-f0-9]{12,64}", str(iid)) or
            not isinstance(secret, str) or not re.fullmatch(r"[A-Za-z0-9_-]{32,64}", secret) or
            type(exp) is not int or not fed_public_key_matches(issuer, verify_key)):
        raise Stop("邀请令牌字段不完整或格式错误。")
    if exp < now:
        raise Stop("邀请令牌已过期，请在现有成员重新生成。")
    endpoint = fed_validate_url(obj.get("e", ""), purpose="endpoint")
    return {"group_id": gid, "endpoint": endpoint, "invite_id": iid, "secret": secret,
            "expires_at": exp, "issuer": issuer, "verify_key": verify_key}


def fed_local_identity(host_state=None, sub_state=None):
    st = host_state if host_state is not None else current()
    sub = sub_state if sub_state is not None else (json.loads(SUBSTATE.read_text()) if SUBSTATE.is_file() else None)
    if not st.get("public") and st.get("phase") != "跨机恢复待复查":
        raise Stop("联合聚合需要本机 S-UI 原生 HTTPS 订阅已就绪。")
    if not sub or not sub.get("owned") or not sub.get("publication"):
        raise Stop("联合聚合需要本机已开启受管 Sub-Store 正式 HTTPS 聚合发布（菜单 05 → 7 或菜单 01）。")
    pub = sub["publication"]
    if pub.get("origin_nets"):
        raise Stop("当前正式聚合处于橙云回源白名单限制模式，无法直接接受其他 VPS 同步请求；请先使用灰云或直连聚合入口。")
    endpoint = fed_validate_url(f"https://{url_host(pub['domain'])}:{pub['port']}", purpose="endpoint")
    sub_route = f"/{st['sub_path']}/{urllib.parse.quote(st['client_name'], safe='')}"
    native_sub_url = fed_validate_url(f"https://{url_host(sub_host(st))}:{st['sub_port']}{sub_route}", purpose="native_sub")
    label = str(st.get("label") or "node").lower()
    return label, endpoint, native_sub_url


class _FedHTTPSConnection(http.client.HTTPSConnection):
    def __init__(self, host, port, addresses, timeout, context):
        super().__init__(host, port, timeout=timeout, context=context)
        self.addresses, self.tls_context = addresses, context

    def connect(self):
        deadline = time.monotonic() + self.timeout
        for address in self.addresses:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            try:
                raw = socket.create_connection((address, self.port), timeout=remaining)
                try:
                    self.sock = self.tls_context.wrap_socket(raw, server_hostname=self.host)
                except BaseException:
                    raw.close()
                    raise
                return
            except OSError:
                continue
        raise Stop("无法通过已验证的地址连接联合 HTTPS 入口。")


def fed_response_message(path, nonce, body, status):
    return fed_canonical("RESPONSE", path, str(status), nonce, body)


def fed_https(url, *, purpose="endpoint", timeout=12):
    clean_ep, ips = fed_validate_url(url, purpose=purpose, with_addresses=True)
    parsed = urllib.parse.urlsplit(clean_ep)
    ctx = FED_SSL_CONTEXT if FED_SSL_CONTEXT is not None else ssl.create_default_context()
    return parsed, _FedHTTPSConnection(parsed.hostname, parsed.port or 443, ips, timeout, ctx)


def fed_rpc(endpoint, path, payload, *, auth_member, sign_key, peer_key, timeout=12):
    body = json.dumps(payload, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    if len(body) > FED_MAX_BODY:
        raise Stop("联合同步报文超过安全上限。")
    headers = {
        "Content-Type": "application/json",
        "Accept": "application/json",
        "User-Agent": "ViaZen-Federation/2.0.2",
        "Connection": "close",
    }
    headers.update(fed_sign_headers(auth_member, sign_key, "POST", path, body))
    _, conn = fed_https(endpoint, timeout=timeout)
    with contextlib.closing(conn):
        conn.request("POST", path, body=body, headers=headers)
        resp = conn.getresponse()
        raw = resp.read(FED_MAX_BODY + 1)
        if len(raw) > FED_MAX_BODY:
            raise Stop("对端联合同步响应超出安全上限。")
        sig = resp.getheader("X-ViaZen-Fed-Response-Sig") or ""
        if resp.status == 200 or sig:
            nonce = headers["X-ViaZen-Fed-Nonce"]
            if not re.fullmatch(r"[a-f0-9]{128}", sig) or not fed_ed25519(peer_key, fed_response_message(path, nonce, raw, resp.status), sig):
                raise Stop("对端联合同步响应签名无效。")
        try:
            data = json.loads(raw.decode("utf-8")) if raw else {}
        except (ValueError, UnicodeError):
            data = {"error": raw.decode("utf-8", errors="replace")[:200]}
        if resp.status == 403 and isinstance(data, dict):
            data["revocation_verified"] = bool(sig) and data.get("error") == "member_revoked"
        return resp.status, data


def fed_fetch_native(url):
    parsed, conn = fed_https(url, purpose="native_sub", timeout=5)
    with contextlib.closing(conn):
        target = urllib.parse.urlunsplit(("", "", parsed.path, parsed.query, ""))
        conn.request("GET", target, headers={"User-Agent": "ViaZen/1.1.1",
                                              "Accept-Encoding": "identity", "Connection": "close"})
        response = conn.getresponse()
        if response.status != 200:
            raise Stop(f"成员原生订阅返回 HTTP {response.status}。")
        raw = response.read(FED_MAX_BODY + 1)
    if not raw or len(raw) > FED_MAX_BODY // 2:
        raise Stop("成员原生订阅为空或超出安全上限。")
    content = "\n".join(subscription_lines(raw))
    if len(content.encode()) > FED_MAX_BODY // 2:
        raise Stop("成员原生订阅解码后超出安全上限。")
    return content


def fed_clear_source(client, name):
    if not name.startswith("vps-fed-") or not SUB_SLUG.fullmatch(name):
        raise Stop("联合来源归属异常，未修改。")
    route = "/api/sub/" + name
    client.call(route, "PATCH", {"source": "local", "url": "", "content": ""})
    cleared = client.call(route)
    if cleared.get("source") != "local" or cleared.get("url") or cleared.get("content"):
        raise Stop("无法隔离旧联合来源。")


def fed_reconcile_local(fed_state, *, api=None, sub_state=None, publish=True):
    with fed_reconcile_lock():
        return _fed_reconcile_local_locked(fed_state, api=api, sub_state=sub_state, publish=publish)


def _fed_reconcile_local_locked(fed_state, *, api=None, sub_state=None, publish=True):
    sub = sub_state if sub_state is not None else (json.loads(SUBSTATE.read_text()) if SUBSTATE.is_file() else None)
    if not sub or not sub.get("owned"):
        raise Stop("未发现受管 Sub-Store 状态，无法校准联合集合。")
    client = api if api is not None else SubStore(sub)
    self_id = fed_state["self_id"]
    if (fed_state.get("superseded_rev") or self_id in (fed_state.get("removed") or {}) or
            self_id not in (fed_state.get("members") or {})):
        return {"revoked_self": True, "superseded": bool(fed_state.get("superseded_rev")),
                "collections": [], "sources": [], "removed_collections": [], "removed_sources": []}
    slugs = fed_member_slugs(fed_state)
    self_slug = slugs[self_id]
    local_source = (sub.get("bridge") or {}).get("source") or f"vps-local-{self_slug}"
    existing_subs = {row["name"]: row for row in client.call("/api/subs")}
    if local_source not in existing_subs:
        raise Stop(f"缺少本机受管来源 {local_source}，请先确认同机桥接正常。")
    source_for = {self_id: local_source}
    desired_remote_sources = []
    prev_managed_srcs = set(sub.get("fed_managed_sources") or [])
    owners = sub.setdefault("fed_source_owners", {})
    prev_managed_cols = set(sub.get("fed_managed_collections") or [])
    unavailable = []
    pending = bool(sub.get("fed_publish_pending"))
    generation = int(time.time())
    # A display label may be reused after revocation. Never attribute its old cache
    # to the next holder, including while the new member is offline.
    desired_owners = {"vps-fed-" + slug: mid for mid, slug in slugs.items() if mid != self_id}
    for name in sorted(prev_managed_srcs & existing_subs.keys()):
        if name in desired_owners:
            continue
        fed_clear_source(client, name)
        owners.pop(name, None)
        pending = True
    last_fetch = {mid: ts for mid, ts in (sub.get("fed_fetch_attempt") or {}).items()
                  if mid in slugs and type(ts) is int}
    deadline = time.monotonic() + 20
    for mid in sorted(slugs.keys() - {self_id}, key=lambda mid: (last_fetch.get(mid, 0), mid)):
        slug = slugs[mid]
        member = fed_state["members"][mid]
        src_name = f"vps-fed-{slug}"
        desired_remote_sources.append(src_name)
        current_source = None
        if src_name in existing_subs:
            if src_name not in prev_managed_srcs:
                raise Stop(f"联合来源 {src_name} 与已有受管范围外的来源重名。")
            current_source = client.call("/api/sub/" + urllib.parse.quote(src_name, safe=""))
        try:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise Stop("对端订阅刷新延后到下一轮。")
            last_fetch[mid] = generation
            status, reply = fed_rpc(member["endpoint"], "/_viazen_fed/native",
                                    {"group_id": fed_state["group_id"]}, auth_member=self_id,
                                    sign_key=fed_state["sign_key"], peer_key=member["verify_key"], timeout=min(5, remaining))
            if status != 200 or not isinstance(reply, dict) or not isinstance(reply.get("content"), str):
                raise Stop("对端原生订阅暂不可用。")
            content = "\n".join(subscription_lines(reply["content"].encode()))
        except (Stop, OSError, ValueError, http.client.HTTPException):
            unavailable.append(slug)
            if owners.get(src_name) == mid and current_source and current_source.get("source") == "local" and current_source.get("content"):
                source_for[mid] = src_name
            elif current_source and (current_source.get("content") or current_source.get("url")):
                fed_clear_source(client, src_name)
                owners.pop(src_name, None)
                pending = True
            continue
        source_for[mid] = src_name
        owners[src_name] = mid
        src_body = {
            "name": src_name,
            "source": "local",
            "content": content,
            "url": "",
            "noFlow": True,
            "noCache": True,
            "ua": "ViaZen/1.1.1",
            "process": [{"type": "Script Operator", "args": {"mode": "script", "content": SUB_NATIVE_NAIVE}}],
        }
        if current_source is not None:
            if any(current_source.get(key) != value for key, value in src_body.items()):
                client.call("/api/sub/" + urllib.parse.quote(src_name, safe=""), "PATCH", src_body)
                pending = True
        else:
            client.call("/api/subs", "POST", src_body)
            prev_managed_srcs.add(src_name)
            sub["fed_managed_sources"] = sorted(prev_managed_srcs)
            pending = True
            if sub_state is None or SUBSTATE.is_file():
                atomic(SUBSTATE, json.dumps(sub))
    desired_collections = {}
    expected_cols = {"viazen-all", *(f"viazen-{slug}" for slug in slugs.values())}
    expected_cols.update(name for name, members in fed_state.get("legacy_aliases", {}).items()
                         if all(mid in slugs for mid in members))
    ordered_mids = sorted(slugs.keys(), key=lambda m: (slugs[m] != self_slug, slugs[m]))
    for mid in ordered_mids:
        slug = slugs[mid]
        if mid in source_for:
            desired_collections[f"viazen-{slug}"] = [source_for[mid]]
    # Explicit combinations refer to identities, never to a mutable display label.
    for alias_name, member_ids in sorted((fed_state.get("legacy_aliases") or {}).items()):
        if alias_name not in desired_collections and len(member_ids) >= 2 and all(mid in source_for for mid in member_ids):
            desired_collections[alias_name] = [source_for[mid] for mid in member_ids]
    # Permanent all-members collection whose URL, secret, and share tokens never rotate on membership change.
    all_sources = [source_for[mid] for mid in sorted(source_for, key=lambda m: slugs[m])]
    extra_all = fed_extra_all_sources_list(
        sub,
        existing_subs,
        forbidden=set(all_sources) | prev_managed_srcs | set(desired_remote_sources) | {local_source},
    )
    all_sources.extend(extra_all)
    desired_collections["viazen-all"] = all_sources
    existing_cols = {row["name"] for row in client.call("/api/collections")}
    for col_name, src_list in desired_collections.items():
        if col_name in existing_cols:
            cur_col = client.call("/api/collection/" + urllib.parse.quote(col_name, safe=""))
            if cur_col.get("subscriptions") != src_list:
                if col_name not in prev_managed_cols:
                    raise Stop(f"集合 {col_name} 已独立使用，保留其原有来源和授权。")
                save_sub_collection(client, col_name, src_list, existing=True)
                pending = True
        else:
            save_sub_collection(client, col_name, src_list, existing=False)
            pending = True
    parked = set(sub.get("fed_legacy_collections", [])) - desired_collections.keys()
    stale_cols = sorted(prev_managed_cols - expected_cols - parked)
    stale_srcs = sorted(s for s in prev_managed_srcs if s not in set(desired_remote_sources) and s != local_source)
    published = (sub.get("publication") or {}).get("collections") or {}
    if publish and sub.get("publication") and (pending or stale_cols or desired_collections.keys() - published.keys()):
        sub["fed_publish_pending"] = True
        if sub_state is None or SUBSTATE.is_file():
            atomic(SUBSTATE, json.dumps(sub))
        substore_publish(
            sub,
            client,
            batch={
                "publish": list(desired_collections.keys()),
                "remove": stale_cols,
                "park": sorted(parked),
            },
        )
        sub.pop("fed_publish_pending", None)
    # Delete stale collections AFTER publication & viazen-all stop referencing them.
    live_cols = {row["name"] for row in client.call("/api/collections")}
    for col_name in stale_cols:
        if col_name in live_cols:
            client.call("/api/collection/" + urllib.parse.quote(col_name, safe=""), "DELETE")
    # Delete stale remote sources AFTER no collection references them.
    ref_sources = {s for row in client.call("/api/collections") for s in (row.get("subscriptions") or [])}
    live_subs = {row["name"] for row in client.call("/api/subs")}
    removed_sources = []
    for src_name in stale_srcs:
        if src_name in live_subs and src_name not in ref_sources:
            client.call("/api/sub/" + urllib.parse.quote(src_name, safe=""), "DELETE")
            removed_sources.append(src_name)
    managed_sources = (set(desired_remote_sources) & prev_managed_srcs) | (set(stale_srcs) - set(removed_sources))
    sub["fed_source_owners"] = {name: mid for name, mid in owners.items() if name in managed_sources}
    sub["fed_managed_sources"] = sorted(managed_sources)
    sub["fed_managed_collections"] = sorted(desired_collections.keys() | (prev_managed_cols & expected_cols) | parked)
    if parked:
        sub["fed_legacy_collections"] = sorted(parked)
    else:
        sub.pop("fed_legacy_collections", None)
    sub["fed_fetch_attempt"] = last_fetch
    managed_all = [x for x in (sub.get("managed_vps_sources") or []) if x not in set(removed_sources)]
    for src_name in sorted(managed_sources):
        if src_name not in managed_all:
            managed_all.append(src_name)
    sub["managed_vps_sources"] = managed_all
    if sub_state is None or SUBSTATE.is_file():
        atomic(SUBSTATE, json.dumps(sub))
    return {
        "revoked_self": False,
        "sources": sorted(managed_sources),
        "collections": list(desired_collections.keys()),
        "removed_collections": stale_cols,
        "removed_sources": removed_sources,
        "unavailable": unavailable,
    }


def fed_push_peers(fed_state, *, timeout=10, reconcile=True, api=None, sub_state=None, scheduled=False):
    self_id = fed_state["self_id"]
    self_member = (fed_state.get("members") or {}).get(self_id)
    if not self_member or fed_state.get("superseded_rev"):
        return fed_state, [], {}
    results = {}
    any_changed = False
    cur = fed_state
    now = int(time.time())
    health = dict(cur.get("peer_health") or {})
    peer_ids = sorted(cur["members"].keys() - {self_id}, key=lambda mid: (health.get(mid, {}).get("last_attempt", 0), mid))
    deadline = time.monotonic() + 25
    for mid in peer_ids:
        if self_id not in cur["members"]:
            break
        peer = cur["members"].get(mid)
        if not peer:
            continue
        rec = dict(health.get(mid) or {"last_ok": 0, "last_attempt": 0, "last_error": "", "failures": 0})
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            results[mid] = {"ok": False, "status": 0, "error": "deferred_by_time_budget"}
            continue
        delay = min(900, FED_SYNC_INTERVAL * 2**min(4, rec.get("failures", 0)))
        if scheduled and rec["last_attempt"] <= now < rec["last_attempt"] + delay:
            continue
        rec["last_attempt"] = now
        try:
            status_code, resp = fed_rpc(
                peer["endpoint"],
                "/_viazen_fed/sync",
                {"state": fed_sync_view(cur)},
                auth_member=self_id,
                sign_key=cur["sign_key"],
                peer_key=peer["verify_key"],
                timeout=min(timeout, remaining),
            )
            if status_code == 200 and isinstance(resp, dict) and isinstance(resp.get("state"), dict):
                remote_view = fed_validate_state(resp["state"])
                with fed_lock():
                    latest = fed_load() if FEDSTATE.is_file() else cur
                    if mid not in latest["members"] or self_id not in latest["members"]:
                        cur = latest
                        continue
                    local_rev = int(latest.get("local_rev") or latest["members"][self_id]["rev"])
                    remote_self = remote_view["members"].get(self_id)
                    if remote_self and int(remote_self["rev"]) > local_rev:
                        latest["superseded_rev"] = int(remote_self["rev"])
                        latest["members"][self_id] = dict(remote_self)
                        cur = latest
                        if FEDSTATE.is_file():
                            fed_save(cur)
                        results[mid] = {"ok": False, "status": 409, "error": "instance_superseded"}
                        break
                    merged, changed = fed_merge_state(latest, remote_view)
                    rec["last_ok"] = now
                    rec["last_error"] = ""
                    rec["failures"] = 0
                    health[mid] = rec
                    merged["peer_health"] = {peer_id: rec for peer_id, rec in health.items()
                                             if peer_id in merged["members"]}
                    cur = merged
                    if FEDSTATE.is_file():
                        fed_save(cur)
                if changed:
                    any_changed = True
                results[mid] = {"ok": True, "status": 200, "changed": changed,
                                "self_seen_rev": remote_self.get("rev") if remote_self else None,
                                "self_seen_endpoint": remote_self.get("endpoint") if remote_self else None}
            elif status_code == 403 and isinstance(resp, dict) and resp.get("revocation_verified"):
                with fed_lock():
                    cur = fed_load()
                    if mid in cur["members"] and self_id in cur["members"]:
                        cur["members"].pop(self_id)
                        cur["removed"][self_id] = {"removed_at": now, "removed_by": mid, "reason": "permanent-removal"}
                        fed_save(cur)
                        any_changed = True
                results[mid] = {"ok": False, "status": 403, "error": "member_revoked"}
            else:
                err = resp.get("error") if isinstance(resp, dict) else None
                if err not in ("unknown_member", "member_revoked", "host_revoked", "stale_timestamp",
                               "invalid_signature", "invalid_sync_state", "replay_detected"):
                    err = "sync_failed"
                rec["last_error"] = f"HTTP {status_code}: {err}"
                rec["failures"] = int(rec.get("failures", 0)) + 1
                health[mid] = rec
                results[mid] = {"ok": False, "status": status_code, "error": err}
        except (Stop, OSError, http.client.HTTPException, ValueError, TypeError, RecursionError) as exc:
            rec["last_error"] = str(exc)[:200]
            rec["failures"] = int(rec.get("failures", 0)) + 1
            health[mid] = rec
            results[mid] = {"ok": False, "status": 0, "error": str(exc)[:200]}
    with fed_lock():
        latest = fed_load() if FEDSTATE.is_file() else cur
        latest["peer_health"] = {mid: rec for mid, rec in health.items() if mid in latest["members"]}
        if FEDSTATE.is_file():
            fed_save(latest)
        cur = latest
    if any_changed and reconcile:
        fed_reconcile_local(cur, api=api, sub_state=sub_state, publish=True)
    return cur, [mid for mid, r in results.items() if not r["ok"]], results


def fed_sync_now(*, force_reconcile=False, timeout=10, api=None, sub_state=None, scheduled=False):
    with fed_lock():
        cur = fed_load()
        if not cur:
            raise Stop("本机尚未加入任何联合聚合组。")
    cur, _, results = fed_push_peers(cur, timeout=timeout, reconcile=False, scheduled=scheduled)
    if force_reconcile or any(result.get("changed") for result in results.values()):
        fed_reconcile_local(cur, api=api, sub_state=sub_state, publish=True)
    return cur


def fed_handle_join(payload, headers, body_bytes, nonce_cache, *, api_factory=None, sub_loader=None, reconcile_hook=None, now=None, defer_post=False):
    now = int(time.time() if now is None else now)
    def error(code, detail):
        response = (code, {"error": detail})
        return (*response, None) if defer_post else response

    if not isinstance(payload, dict):
        return error(400, "invalid_payload")
    gid = payload.get("group_id", "")
    iid = payload.get("invite_id", "")
    secret = payload.get("secret", "")
    raw_member = payload.get("member")
    if (not isinstance(raw_member, dict) or not re.fullmatch(r"[a-f0-9]{16}", str(iid)) or
            not isinstance(secret, str) or not re.fullmatch(r"[A-Za-z0-9_-]{32,64}", secret)):
        return error(400, "missing_fields")
    mid = raw_member.get("member_id")
    if not isinstance(mid, str) or not re.fullmatch(r"[a-f0-9]{64}", mid):
        return error(400, "invalid_member")
    with fed_lock():
        state = fed_load()
        if not state:
            return error(404, "federation_not_configured")
        if gid != state["group_id"]:
            return error(403, "group_mismatch")
        if state["self_id"] not in state["members"]:
            return error(403, "host_revoked")
        if mid in (state.get("removed") or {}):
            return error(403, "member_revoked")
        inv = (state.get("invites") or {}).get(iid)
        if not inv or inv.get("created_by") != state["self_id"]:
            return error(403, "invalid_invite")
        if inv.get("revoked"):
            return error(403, "invite_revoked")
        if inv.get("used_by") and inv["used_by"] != mid:
            return error(403, "invite_used")
        if int(inv.get("expires_at", 0)) < now:
            return error(403, "invite_expired")
        actual_hash = hashlib.sha256(secret.encode("utf-8")).hexdigest()
        if not hmac.compare_digest(actual_hash, inv["secret_hash"]):
            return error(403, "invalid_invite_secret")
        try:
            member = fed_validate_member(gid, mid, raw_member)
            code, detail = fed_verify_request(
                {"members": {mid: member}}, "POST", "/_viazen_fed/join", headers, body_bytes, nonce_cache, now=now
            )
        except Stop:
            return error(400, "invalid_member")
        if code != 200:
            return error(code, detail)
        if inv.get("used_by") == mid and state["members"].get(mid) == member:
            result = (200, {"ok": True, "state": fed_sync_view(state)})
            return (*result, None) if defer_post else result
        if mid in state["members"]:
            return error(409, "member_already_registered")
        if len(state["members"]) >= FED_MAX_MEMBERS:
            return error(409, "member_limit")
        inv["used_by"] = mid
        inv["used_at"] = now
        state["members"][mid] = member
        try:
            fed_save(state)
        except Stop:
            return error(409, "state_limit")
        response_view = fed_sync_view(state)
        snapshot = json.loads(json.dumps(state))

    def _post_join():
        if reconcile_hook is not None:
            reconcile_hook(snapshot)
            return
        with _FED_RECONCILE_LOCK:
            try:
                latest = fed_load() or snapshot
                sub = sub_loader() if sub_loader else None
                api = api_factory(sub) if api_factory else None
                fed_reconcile_local(latest, api=api, sub_state=sub, publish=True)
            except (Stop, OSError, ValueError):
                pass
        try:
            fed_push_peers(fed_load() or snapshot, timeout=8, reconcile=False)
        except (Stop, OSError, ValueError):
            pass

    if defer_post:
        return 200, {"ok": True, "state": response_view}, _post_join
    _post_join()
    return 200, {"ok": True, "state": response_view}


def fed_handle_sync(headers, body_bytes, nonce_cache, *, api_factory=None, sub_loader=None, reconcile_hook=None, now=None, defer_post=False):
    now = int(time.time() if now is None else now)
    if len(body_bytes) > FED_MAX_BODY:
        return (413, {"error": "payload_too_large"}, None) if defer_post else (413, {"error": "payload_too_large"})
    try:
        payload = json.loads(body_bytes.decode("utf-8"))
    except (ValueError, UnicodeError, RecursionError):
        return (400, {"error": "invalid_json"}, None) if defer_post else (400, {"error": "invalid_json"})
    if not isinstance(payload, dict) or not isinstance(payload.get("state"), dict):
        return (400, {"error": "missing_state"}, None) if defer_post else (400, {"error": "missing_state"})
    with fed_lock():
        state = fed_load()
        if not state:
            return (404, {"error": "federation_not_configured"}, None) if defer_post else (404, {"error": "federation_not_configured"})
        if state.get("superseded_rev"):
            return (409, {"error": "instance_superseded"}, None) if defer_post else (409, {"error": "instance_superseded"})
        if state["self_id"] not in state["members"]:
            return (403, {"error": "host_revoked"}, None) if defer_post else (403, {"error": "host_revoked"})
        code, detail = fed_verify_request(state, "POST", "/_viazen_fed/sync", headers, body_bytes, nonce_cache, now=now)
        if code != 200:
            return (code, {"error": detail}, None) if defer_post else (code, {"error": detail})
        try:
            remote_state = fed_validate_state(payload["state"])
            if remote_state["group_id"] != state["group_id"]:
                raise Stop("group_mismatch")
            local_rev = int(state.get("local_rev") or state["members"][state["self_id"]]["rev"])
            remote_self = remote_state["members"].get(state["self_id"])
            if remote_self and int(remote_self["rev"]) > local_rev:
                state["superseded_rev"] = int(remote_self["rev"])
                state["members"][state["self_id"]] = dict(remote_self)
                fed_save(state)
                return (409, {"error": "instance_superseded"}, None) if defer_post else (409, {"error": "instance_superseded"})
            if payload.get("read_only") is True:
                merged, changed = state, False
            else:
                merged, changed = fed_merge_state(state, remote_state)
                if changed:
                    fed_save(merged)
        except (Stop, ValueError, TypeError):
            return (403, {"error": "invalid_sync_state"}, None) if defer_post else (403, {"error": "invalid_sync_state"})
        response_view = fed_sync_view(merged)
        snapshot = json.loads(json.dumps(merged))

    def _post_sync():
        if reconcile_hook is not None:
            reconcile_hook(snapshot)
            return
        with _FED_RECONCILE_LOCK:
            try:
                latest = fed_load() or snapshot
                sub = sub_loader() if sub_loader else None
                api = api_factory(sub) if api_factory else None
                fed_reconcile_local(latest, api=api, sub_state=sub, publish=True)
            except (Stop, OSError, ValueError):
                pass

    post_fn = _post_sync if changed else None
    if defer_post:
        return 200, {"ok": True, "changed": changed, "state": response_view}, post_fn
    if post_fn is not None:
        post_fn()
    return 200, {"ok": True, "changed": changed, "state": response_view}


def fed_handle_native(headers, body, nonce_cache):
    try:
        payload = json.loads(body)
    except (ValueError, RecursionError):
        return 400, {"error": "invalid_json"}
    with fed_lock():
        state = fed_load()
        if state and state.get("superseded_rev"):
            return 409, {"error": "instance_superseded"}
        if not state or state["self_id"] not in state["members"]:
            return 403, {"error": "host_unavailable"}
        if not isinstance(payload, dict) or payload.get("group_id") != state["group_id"]:
            return 403, {"error": "group_mismatch"}
        code, member = fed_verify_request(state, "POST", "/_viazen_fed/native", headers, body, nonce_cache)
    if code != 200:
        return code, {"error": member}
    try:
        content = fed_fetch_native(state["native_sub_url"])
        if STATE.is_file():
            try:
                content = apply_cn_display_names_to_uri_body(content, json.loads(STATE.read_text()))
            except (OSError, ValueError):
                pass
    except (Stop, OSError, ValueError, http.client.HTTPException):
        return 502, {"error": "native_unavailable"}
    with fed_lock():
        current_state = fed_load()
        if not current_state or current_state.get("superseded_rev") or current_state["self_id"] not in current_state["members"] or current_state["group_id"] != state["group_id"] or member not in current_state["members"]:
            return 403, {"error": "member_revoked"}
        fed_nat_receipt(headers,current_state,member)
    return 200, {"content": content}


def make_federation_server(host_addr, port_num, *, api_factory=None, sub_loader=None, reconcile_hook=None):
    nonce_cache = _FedNonceCache()

    class FederationHandler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):
            return

        timeout = 12

        def _send_json(self, code, obj):
            raw = json.dumps(obj, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
            self.close_connection = True
            signature = None
            nonce = self.headers.get("X-ViaZen-Fed-Nonce") or ""
            signable = code == 200 or (code == 403 and obj.get("error") == "member_revoked")
            if signable and re.fullmatch(r"[A-Za-z0-9_-]{16,64}", nonce):
                state = fed_load()
                if state:
                    signature = fed_ed25519(state["sign_key"], fed_response_message(self.path, nonce, raw, code))
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(raw)))
            self.send_header("Cache-Control", "private, no-store")
            self.send_header("Connection", "close")
            if signature:
                self.send_header("X-ViaZen-Fed-Response-Sig", signature)
            self.end_headers()
            self.wfile.write(raw)
            self.wfile.flush()

        def do_GET(self):
            self._send_json(405, {"error": "method_not_allowed"})

        def do_HEAD(self):
            self._send_json(405, {"error": "method_not_allowed"})

        def do_POST(self):
            try:
                length = int(self.headers.get("Content-Length") or "0")
            except ValueError:
                self._send_json(400, {"error": "invalid_content_length"})
                return
            if length <= 0 or length > FED_MAX_BODY:
                self._send_json(413 if length > FED_MAX_BODY else 400, {"error": "invalid_body_size"})
                return
            body = self.rfile.read(length)
            if len(body) != length:
                self._send_json(400, {"error": "incomplete_body"})
                return
            path = self.path
            if path == "/_viazen_fed/join":
                try:
                    payload = json.loads(body.decode("utf-8"))
                except (ValueError, UnicodeError, RecursionError):
                    self._send_json(400, {"error": "invalid_json"})
                    return
                code, resp, post_fn = fed_handle_join(payload, dict(self.headers.items()), body, nonce_cache, api_factory=api_factory, sub_loader=sub_loader, reconcile_hook=reconcile_hook, defer_post=True)
                self._send_json(code, resp)
                if post_fn is not None:
                    post_fn()
            elif path == "/_viazen_fed/sync":
                code, resp, post_fn = fed_handle_sync(dict(self.headers.items()), body, nonce_cache, api_factory=api_factory, sub_loader=sub_loader, reconcile_hook=reconcile_hook, defer_post=True)
                self._send_json(code, resp)
                if post_fn is not None:
                    post_fn()
            elif path == "/_viazen_fed/native":
                code, resp = fed_handle_native(dict(self.headers.items()), body, nonce_cache)
                self._send_json(code, resp)
            else:
                self._send_json(404, {"error": "not_found"})

    class ThreadedFedServer(http.server.ThreadingHTTPServer):
        allow_reuse_address = True
        daemon_threads = True
        slots = threading.BoundedSemaphore(8)

        def process_request(self, request, client_address):
            if not self.slots.acquire(blocking=False):
                self.shutdown_request(request)
                return
            try:
                super().process_request(request, client_address)
            except RuntimeError:
                self.slots.release()
                raise

        def process_request_thread(self, request, client_address):
            try:
                super().process_request_thread(request, client_address)
            finally:
                self.slots.release()

    return ThreadedFedServer((host_addr, port_num), FederationHandler)


def ensure_federation_service(fed_state):
    substore_unit(FED_SERVICE, f"""[Unit]
Description=ViaZen leaderless federation sync daemon
Requires=viazen-substore.service
After=viazen-substore.service viazen-aggregate.service network-online.target
[Service]
Type=simple
ExecStart=/usr/bin/env bash {SCRIPT} federation-daemon
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
ProtectHome=yes
[Install]
WantedBy=multi-user.target
""")
    operation(["systemctl", "daemon-reload"])
    operation(["systemctl", "enable", "--now", FED_SERVICE])
    port_num = fed_state["local_port"]
    deadline = time.monotonic() + 45
    while time.monotonic() < deadline:
        try:
            with contextlib.closing(http.client.HTTPConnection("127.0.0.1", port_num, timeout=2)) as conn:
                conn.request("GET", "/_viazen_fed/sync")
                response = conn.getresponse()
                if response.status == 405 and json.loads(response.read(512)).get("error") == "method_not_allowed":
                    return
                raise Stop("联合监听端口由其他应用占用。")
        except (OSError, http.client.HTTPException):
            time.sleep(0.2)
    raise Stop("联合同步守护服务未能在规定时间内就绪。")


def run_federation_daemon():
    require_root()
    state = fed_load()
    if not state:
        raise Stop("未找到联合聚合状态文件，无法启动同步守护。")
    stop_event = threading.Event()
    refresh = threading.Event()
    server = make_federation_server("127.0.0.1", state["local_port"], reconcile_hook=lambda _: refresh.set())

    def _shutdown(_signum, _frame):
        stop_event.set()
        refresh.set()
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, _shutdown)
    signal.signal(signal.SIGINT, _shutdown)

    def _sync_loop():
        if stop_event.wait(15):
            return
        while not stop_event.is_set():
            requested = refresh.is_set()
            refresh.clear()
            try:
                with shell_lock("联合来源自动刷新"):
                    fed_sync_now(force_reconcile=True, timeout=10, scheduled=not requested)
            except (Stop, OSError, ValueError):
                pass
            refresh.wait(FED_SYNC_INTERVAL)

    threading.Thread(target=_sync_loop, daemon=True).start()
    try:
        server.serve_forever(poll_interval=0.5)
    finally:
        server.server_close()


def fed_choose_local_port():
    taken = used_ports()
    p = next((n for n in range(3351, 3400) if n not in taken), None)
    if p is None:
        raise Stop("缺少可用的本机联合同步回环端口（3351-3399）。")
    return p


FED_NAT_SERVICE = "viazen-fed-nat.service"


def fed_nat_cfg_valid(cfg):
    if not isinstance(cfg, dict) or cfg.get("phase") not in ("preparing", "prepared", "active", "retiring"):
        return False
    domain = cfg.get("domain", "")
    if not isinstance(domain, str) or not re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+", domain) or len(domain)>253 or ip_identity(domain) is not None:
        return False
    return (all(type(cfg.get(k)) is int and 1024 <= cfg[k] <= 65535 for k in ("port", "external_port"))
            and isinstance(cfg.get("old_endpoint"), str)
            and all(isinstance(cfg.get(k), str) and cfg[k] for k in ("group_id", "self_id"))
            and isinstance(cfg.get("marker"), str) and bool(re.fullmatch(r"[a-f0-9]{64}", cfg["marker"]))
            and type(cfg.get("added_nat_port")) is bool)


def fed_nat_endpoint(cfg):
    if not fed_nat_cfg_valid(cfg):
        raise Stop("NAT 联邦状态无效，已拒绝继续。")
    return f"https://{cfg['domain']}:{cfg['external_port']}"


def fed_nat_publish_endpoint(fed_state, endpoint):
    endpoint = fed_validate_url(endpoint)
    out = json.loads(json.dumps(fed_state))
    mid = out["self_id"]
    if mid not in out["members"] or mid in out.get("removed", {}) or out.get("superseded_rev"):
        raise Stop("当前联邦身份已撤销或被替代。")
    row = out["members"][mid]
    if int(out.get("local_rev") or row["rev"]) != row["rev"]:
        raise Stop("本机成员版本不匹配，拒绝覆盖较新签名。")
    fed_validate_member(out["group_id"], mid, row)
    if row["endpoint"] == endpoint:
        return out
    row["endpoint"] = endpoint
    row["rev"] += 1
    row["updated_at"] = max(int(time.time()), row["updated_at"]+1)
    row["proof"] = fed_ed25519(out["sign_key"], fed_member_message(out["group_id"], row))
    fed_validate_member(out["group_id"], mid, row)
    out["local_rev"] = row["rev"]
    return out


def fed_nat_nginx_text(cfg, upstream_port):
    if not fed_nat_cfg_valid(cfg) or type(upstream_port) is not int or not 1024 <= upstream_port <= 65535 or upstream_port == cfg["port"]:
        raise Stop("NAT 联邦监听配置不安全。")
    d=cfg["domain"]; p=cfg["port"]; e=cfg["external_port"]; loc=BASE/"fed-nat"
    # No admin, subscription or arbitrary URI proxy. Raw URI must match, not just Nginx normalized path.
    locations='\n'.join(f'''    location = {route} {{
      if ($request_uri != "{route}") {{ return 404; }}
      if ($request_method != POST) {{ return 405; }}
      limit_req zone=fed_nat_ip burst=10 nodelay;
      proxy_pass_request_headers off;
      proxy_http_version 1.1;
      proxy_set_header Host {d}:{e};
      proxy_set_header Connection close;
      proxy_set_header Content-Type application/json;
      proxy_set_header X-ViaZen-Fed-Member $http_x_viazen_fed_member;
      proxy_set_header X-ViaZen-Fed-TS $http_x_viazen_fed_ts;
      proxy_set_header X-ViaZen-Fed-Nonce $http_x_viazen_fed_nonce;
      proxy_set_header X-ViaZen-Fed-Sig $http_x_viazen_fed_sig;
      proxy_set_header X-ViaZen-Fed-Nat {cfg['marker']};
      proxy_connect_timeout 5s;
      proxy_read_timeout 40s;
      proxy_pass http://127.0.0.1:{upstream_port};
      add_header Cache-Control "private, no-store" always;
    }}
''' for route in ('/_viazen_fed/join','/_viazen_fed/sync','/_viazen_fed/native'))
    return f'''user www-data;
pid /run/viazen-fed-nat.pid;
error_log /dev/null crit;
events {{ worker_connections 64; }}
http {{
  access_log off;
  server_tokens off;
  client_header_timeout 10s;
  client_body_timeout 10s;
  client_max_body_size 256k;
  limit_req_zone $binary_remote_addr zone=fed_nat_ip:1m rate=5r/s;
  server {{
    listen 0.0.0.0:{p} ssl;
    server_name {d};
    ssl_certificate {loc}/fullchain.pem;
    ssl_certificate_key {loc}/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    if ($http_host != "{d}:{e}") {{ return 421; }}
    {locations}
    location / {{ return 404; }}
  }}
}}
'''


def fed_nat_verify_ddns(domain):
    if not ddns_conf_path().is_file() or ddns_conf_path().is_symlink() or not active("viazen-ddns.timer"):
        raise Stop("请先通过 07→6 配置并启用现有灰云 IPv4 DDNS。")
    cfg=json.loads(ddns_conf_path().read_text(encoding="utf-8"))
    if domain not in cfg.get("hosts", []) or not cfg.get("zone_id") or not cfg.get("last_ip"):
        raise Stop("只能复用本机已有且已同步的 DDNS 主机名。")
    tok=private_record(ddns_token_path(), limit=2048)
    if not tok:
        raise Stop("DDNS 凭据不可用；原配置未更改。")
    # Read-only Cloudflare query: require one grey A record, no AAAA/CNAME or ambiguous ownership.
    records=cloudflare(tok.strip(), "GET", f"zones/{cfg['zone_id']}/dns_records?name={urllib.parse.quote(domain,safe='')}") or []
    address_records=[row for row in records if row.get("type") in ("A","AAAA","CNAME")]
    if len(address_records)!=1 or address_records[0].get("type")!="A" or address_records[0].get("proxied") is not False or address_records[0].get("content")!=cfg["last_ip"]:
        raise Stop("DDNS 必须只有唯一灰云 A，无 AAAA、CNAME；不执行 DNS 修改。")
    expected=valid_ip(cfg["last_ip"],4)
    if not ipaddress.ip_address(expected).is_global or dns_addresses(domain)!={expected}:
        raise Stop("当前公网 A 解析尚未与 DDNS 同步，请等待 TTL 或在 07→6 手动同步后重试。")


def fed_nat_local_probe(cfg, fs):
    if not fed_nat_cfg_valid(cfg) or not fs or fs.get("superseded_rev") or fs["self_id"] not in fs["members"] or fs["self_id"]!=cfg["self_id"] or fs["group_id"]!=cfg["group_id"]:
        raise Stop("NAT 联邦身份无效，已拒绝签名回读。")
    path="/_viazen_fed/native"
    body=json.dumps({"group_id":fs["group_id"]},separators=(",", ":")).encode("utf-8")
    headers=fed_sign_headers(fs["self_id"], fs["sign_key"], "POST", path, body)
    headers.update({"Content-Type":"application/json","Host":f"{cfg['domain']}:{cfg['external_port']}"})
    ctx=FED_SSL_CONTEXT if FED_SSL_CONTEXT is not None else ssl.create_default_context()
    with contextlib.closing(_FedHTTPSConnection(cfg["domain"],cfg["port"],("127.0.0.1",),15,ctx)) as conn:
        conn.request("POST",path,body=body,headers=headers)
        reply=conn.getresponse(); raw=reply.read(FED_MAX_BODY+1)
        sig=reply.getheader("X-ViaZen-Fed-Response-Sig") or ""
        if reply.status!=200 or len(raw)>FED_MAX_BODY or not re.fullmatch(r"[a-f0-9]{128}",sig) or not fed_ed25519(fs["members"][fs["self_id"]]["verify_key"],fed_response_message(path,headers["X-ViaZen-Fed-Nonce"],raw,reply.status),sig):
            raise Stop("NAT HTTPS 本机真实签名 /native 回读失败。")
        data=json.loads(raw)
        if not isinstance(data.get("content"),str) or not data["content"].strip():
            raise Stop("NAT 联邦 /native 返回空。")


def fed_nat_receipt(headers, fs, member):
    try:
        cfg=json.loads(STATE.read_text()).get("fed_nat")
        if not fed_nat_cfg_valid(cfg) or cfg["phase"] not in ("active","prepared","retiring","preparing") or cfg["group_id"]!=fs["group_id"] or cfg["self_id"]!=fs["self_id"] or member==fs["self_id"]:
            return
        marker=next((v for k,v in headers.items() if k.lower()=="x-viazen-fed-nat"),"")
        if not hmac.compare_digest(cfg["marker"],marker):
            return
        path=BASE/"fed-nat"/"receipts.json"
        if path.is_symlink():
            return
        try: old=json.loads(path.read_text()) if path.is_file() else {}
        except (ValueError,OSError): old={}
        old={k:v for k,v in old.items() if k in fs["members"]}
        old[member]={"rev":fs["members"][fs["self_id"]]["rev"],"ts":int(time.time())}
        atomic(path,json.dumps(old),0o600)
    except (OSError,ValueError,KeyError,TypeError):
        pass


def fed_nat_prepare(state, fs):
    if state.get("fed_nat"):
        raise Stop("已有待验证或活动 NAT 联邦入口；请先检查状态或停用，不重复创建。")
    if not ipv6_enabled(state) or state.get("address6") or state.get("staged") or state.get("admin_locked"):
        raise Stop("此功能仅用于已完成部署且无公网 IPv4 的原生 IPv6 实例。")
    if not active(FED_SERVICE) or fs.get("superseded_rev") or fs["self_id"] not in fs["members"]:
        raise Stop("必须先完成原联邦成员登记并保持服务运行。")
    _,original,native_url=fed_local_identity(state)
    if fs["members"][fs["self_id"]]["endpoint"]!=original or fs["native_sub_url"]!=native_url:
        raise Stop("当前签名联邦入口与本机原 IPv6 发布地址不一致；先解决原端点状态。不覆盖未知签名入口。")
    if (BASE/"fed-nat"/"nginx.conf").exists() or (UNITS/FED_NAT_SERVICE).exists():
        raise Stop("存在未登记的 NAT 联邦残留，请先检查，不覆盖。")
    domain=host(ask("输入已配置的 A-only DDNS 主机名（例 ssh-tw01.example.net）"))
    local=port(ask("输入实际已由服务商映射的内部 TCP 端口（不要使用 SSH 端口）"))
    external=port(ask("输入对应公网 TCP 端口",str(local)))
    if min(local,external)<1024 or local in used_ports() or local in state.get("plan",{}).values() or local in firewall_protected(state,listeners()) or local in state.get("port_rules",{}).get("tcp",{}).get("closed",[]):
        raise Stop("端口非独立可用或与已保护服务冲突。")
    fed_nat_verify_ddns(domain)
    if not confirm(f"授权仅此映射 {domain}:{external}→TCP {local}，只开放签名联邦 RPC，不开放管理或原始订阅接口。确认真实服务商映射？"):
        return
    loc=BASE/"fed-nat"
    cfg={"phase":"preparing","domain":domain,"port":local,"external_port":external,
         "old_endpoint":fs["members"][fs["self_id"]]["endpoint"],"group_id":fs["group_id"],"self_id":fs["self_id"],"marker":secrets.token_hex(32),"added_nat_port":local not in nat_ipv4_allowed_ports(state)["tcp"]}
    if not confirm("为该 DDNS 域名签发独立 DNS-01 TLS 证书，保留其他证书与 DDNS？"):
        return
    token=cloudflare_token(json.loads(ddns_conf_path().read_text())["zone"])
    blob,source=certificate_material([domain],"fed-nat",edge=True,dns_token=token)
    cfg["certificate_source"]=source
    new=json.loads(json.dumps(state)); new["fed_nat"]=cfg
    allowed=nat_ipv4_allowed_ports(state); nat=dict(new.get("nat_ipv4") or {})
    nat.update({"enabled":True,"tcp":sorted(allowed["tcp"]|{local}),"udp":sorted(allowed["udp"])})
    new["nat_ipv4"]=nat
    # Ownership and authorization persist BEFORE files/service; crashes can resume, not orphan.
    save(new)
    fed_nat_install_listener(new, fs, blob=blob)


def fed_nat_install_listener(state, fs, *, blob=None):
    cfg=state.get("fed_nat")
    if not fed_nat_cfg_valid(cfg) or cfg["phase"]=="retiring" or cfg["self_id"]!=fs["self_id"] or cfg["group_id"]!=fs["group_id"] or fs.get("superseded_rev") or fs["self_id"] not in fs["members"]:
        raise Stop("NAT 联邦身份或阶段无效，不能恢复监听。")
    if cfg["port"] not in nat_ipv4_allowed_ports(state)["tcp"]:
        raise Stop("NAT 端口已失去明确授权，拒绝开启。")
    if cfg["port"] in used_ports() and not active(FED_NAT_SERVICE):
        raise Stop("NAT 预留端口已被其他进程占用；未覆盖。")
    if fs["members"][fs["self_id"]]["endpoint"] not in (cfg["old_endpoint"],fed_nat_endpoint(cfg)):
        raise Stop("签名成员地址已改变，拒绝重新创建旧入口。")
    fed_nat_verify_ddns(cfg["domain"])
    loc=BASE/"fed-nat"; source=cfg.get("certificate_source","")
    if loc.is_symlink() or any((loc/n).is_symlink() for n in ("nginx.conf","fullchain.pem","privkey.pem","receipts.json")) or (UNITS/FED_NAT_SERVICE).is_symlink():
        raise Stop("NAT 联邦候选路径异常（符号链接），拒绝覆盖。")
    if blob is None:
        if re.fullmatch(r"acme:fed-nat-[a-f0-9]{20}",source):
            record=ACME/"registry"/(source[5:]+".json")
            item=json.loads(record.read_text())
            if item.get("purpose")!="fed-nat" or item.get("names")!=[cfg["domain"]]:
                raise Stop("NAT 联邦证书登记不匹配。")
            live=ACME/"config/live"/source[5:]
            blob=verify_names(live/"fullchain.pem",live/"privkey.pem",[cfg["domain"]])
        elif source=="import" and (loc/"fullchain.pem").is_file() and (loc/"privkey.pem").is_file():
            blob=verify_names(loc/"fullchain.pem",loc/"privkey.pem",[cfg["domain"]])
        else:
            raise Stop("待完成的导入证书缺失。若尚未发布，请先退役后重新准备。")
    nginx=ensure_nginx()
    atomic(loc/"fullchain.pem",blob[0]); atomic(loc/"privkey.pem",blob[1])
    atomic(loc/"nginx.conf",fed_nat_nginx_text(cfg,fs["local_port"]))
    operation([nginx,"-t","-c",loc/"nginx.conf"])
    substore_unit(FED_NAT_SERVICE,f"""[Unit]
Description=ViaZen restricted IPv4 NAT federation HTTPS
After=network-online.target {FED_SERVICE} viazen-guard.service
Requires={FED_SERVICE} viazen-guard.service
[Service]
Type=simple
ExecStart={nginx} -c {loc/'nginx.conf'} -g 'daemon off;'
ExecReload=/bin/kill -HUP $MAINPID
Restart=on-failure
RestartSec=3
[Install]
WantedBy=multi-user.target
""")
    refresh_guard(state)
    operation(["systemctl","daemon-reload"])
    operation(["systemctl","enable",FED_NAT_SERVICE])
    operation(["systemctl","restart",FED_NAT_SERVICE])
    fed_nat_local_probe(cfg,fs)
    bind_certificate(source,loc/"fullchain.pem",loc/"privkey.pem",FED_NAT_SERVICE,cfg["domain"],cfg["port"])
    if cfg["phase"]=="preparing": cfg["phase"]="prepared"; save(state)
    print("独立入口已准备，本机 TLS 和真实签名 /native 回读成功；当前签名入口未自动更改。")
    print("请在 IPv4 可达的另一成员 SSH 终端验证（应返回 405）：")
    print(f"curl -4 -sS --max-time 12 -o /dev/null -w '%{{http_code}}\\n' {fed_nat_endpoint(cfg)}/_viazen_fed/sync")


def fed_nat_transition(state, *, retire=False):
    cfg=state.get("fed_nat")
    if not fed_nat_cfg_valid(cfg):
        raise Stop("无有效 NAT 联邦准备记录。")
    with fed_lock():
        fs=fed_load()
        lost=not fs or fs["group_id"]!=cfg["group_id"] or fs["self_id"]!=cfg["self_id"] or fs.get("superseded_rev") or fs["self_id"] not in fs["members"]
        endpoint=None if lost else fs["members"][fs["self_id"]]["endpoint"]
    if lost:
        if retire and confirm("原成员身份已撤销、替代或不存在；只停用本机旧 NAT 监听，不签名、不恢复旧身份。确认？"):
            fed_nat_cleanup(state,cfg)
            return
        raise Stop("联邦身份发生变化，拒绝发布或迁移。可选择 3 仅清理本地入口。")
    if endpoint not in (cfg["old_endpoint"],fed_nat_endpoint(cfg)):
        raise Stop("已有不同的成员入口，拒绝覆盖。")
    if retire:
        target=cfg["old_endpoint"]
        if not confirm("恢复原 IPv6 联邦地址，保留旧 NAT 监听直到所有成员确认？"):
            return
    else:
        if cfg["phase"] not in ("prepared","active"):
            raise Stop("停用尚未完成，不能直接反转迁移。")
        fed_nat_verify_ddns(cfg["domain"])
        fed_nat_local_probe(cfg,fs)
        if not confirm("外部 IPv4 成员已真实验证此 HTTPS 入口返回 405（非本机回环）？现在签名发布新入口。"):
            return
        target=fed_nat_endpoint(cfg)
    never_published=retire and cfg["phase"] in ("preparing","prepared") and endpoint==cfg["old_endpoint"]
    if never_published:
        fed_nat_cleanup(state,cfg)
        return
    # First recover/merge the newest signed view from reachable peers; never overwrite a fenced instance.
    fs,_,_=fed_push_peers(fs,timeout=5,reconcile=False)
    with fed_lock():
        fs=fed_load()
        if not fs or fs["group_id"]!=cfg["group_id"] or fs["self_id"]!=cfg["self_id"] or fs.get("superseded_rev") or fs["self_id"] not in fs["members"] or fs["members"][fs["self_id"]]["endpoint"] not in (cfg["old_endpoint"],fed_nat_endpoint(cfg)):
            raise Stop("联邦身份或较新签名发生变化，拒绝发布。")
        fs=fed_nat_publish_endpoint(fs,target); fed_save(fs)
    cfg["phase"]="retiring" if retire else "active"
    save(state)
    fs,failed,result=fed_push_peers(fs,timeout=8,reconcile=True)
    if not retire:
        print("已发布更高签名版本；未在线成员以后自动同步。实际 /native 成功回读请查看状态，不能仅凭登记确认。")
        return
    # A peer can hold its old roster while offline, so retain listener until all current peers acknowledge.
    self_row=fs["members"].get(fs["self_id"],{})
    pending=[mid for mid in fs["members"] if mid!=fs["self_id"] and
             (not result.get(mid,{}).get("ok") or result[mid].get("self_seen_endpoint")!=target or result[mid].get("self_seen_rev")!=self_row.get("rev"))]
    if failed or pending or fs.get("superseded_rev") or fs["self_id"] not in fs["members"]:
        print("仍有成员未确认新的原 IPv6 入口；保留 NAT 监听，待成员恢复后重试停用。")
        return
    fed_nat_cleanup(state,cfg)


def fed_nat_cleanup(state,cfg):
    # Stop only our unit, verify stopped before unlink; absence is idempotent after a crash.
    operation(["systemctl","disable","--now",FED_NAT_SERVICE],check=False)
    if active(FED_NAT_SERVICE):
        raise Stop("NAT 联邦服务仍在运行；保留状态与防火墙，稍后重试退役。")
    (UNITS/FED_NAT_SERVICE).unlink(missing_ok=True)
    operation(["systemctl","daemon-reload"])
    # Detach only this unique renewal service; never delete certificate/account/sibling bindings.
    source=cfg.get("certificate_source","")
    if re.fullmatch(r"acme:fed-nat-[a-f0-9]{20}",source):
        record=ACME/"registry"/(source[5:]+".json")
        if record.is_file() and not record.is_symlink():
            item=json.loads(record.read_text())
            if item.get("service")==FED_NAT_SERVICE:
                for field in ("cert","key","service","domain","port","probe"): item.pop(field,None)
                atomic(record,json.dumps(item),0o600)
    for name in ("nginx.conf","fullchain.pem","privkey.pem","receipts.json"):
        (BASE/"fed-nat"/name).unlink(missing_ok=True)
    if cfg["added_nat_port"]:
        n=state.get("nat_ipv4") or {}; n["tcp"]=[v for v in n.get("tcp",[]) if v!=cfg["port"]]
        if not n.get("tcp") and not n.get("udp"): state.pop("nat_ipv4",None)
    state.pop("fed_nat",None); refresh_guard(state); save(state)
    print("已停用 NAT 联邦入口；原 IPv6、节点、订阅、DDNS 和签名身份保留。")


def fed_nat_menu():
    state=current(); fs=fed_load()
    cfg=state.get("fed_nat")
    if not fs and not fed_nat_cfg_valid(cfg): raise Stop("本机尚未加入联邦。")
    print("\nIPv4 NAT 联邦入口（不改变节点或订阅原地址）")
    if fed_nat_cfg_valid(cfg):
        print("阶段",cfg["phase"],"入口",fed_nat_endpoint(cfg),"服务", "运行" if active(FED_NAT_SERVICE) else "停止")
        self_row=(fs or {}).get("members",{}).get((fs or {}).get("self_id"),{})
        print("当前签名入口",self_row.get("endpoint","不可用"))
        try: receipts=json.loads((BASE/"fed-nat"/"receipts.json").read_text())
        except (OSError,ValueError): receipts={}
        rev=self_row.get("rev")
        slugs=fed_member_slugs(fs) if fs else {}
        observed=[slugs.get(k,k[:8]) for k,v in receipts.items() if k in (fs or {}).get("members",{}) and v.get("rev")==rev]
        print("当前签名版本已实际成功 /native 回读的远端成员：",", ".join(observed) or "尚未观察到")
    else: print("尚未启用。")
    choice=menu_choice("1 准备 NAT HTTPS 入口，2 验证并签名发布，3 停用并恢复原 IPv6，0 返回",range(4),0)
    if choice=="1":
        if not fs: raise Stop("原联邦身份不存在；请先清理旧 NAT 入口。")
        if fed_nat_cfg_valid(cfg):
            if confirm("恢复已记录的独立 NAT 联邦监听，只验证原授权，不更改签名入口或 DDNS？"):
                fed_nat_install_listener(state,fs)
        else: fed_nat_prepare(state,fs)
    elif choice=="2": fed_nat_transition(state)
    elif choice=="3": fed_nat_transition(state,retire=True)



def fed_new_member(gid, label, endpoint):
    self_id, verify_key, sign_key = fed_keypair()
    now = int(time.time())
    row = {"member_id": self_id, "verify_key": verify_key, "label": label,
           "endpoint": endpoint,
           "joined_at": now, "updated_at": now, "rev": 1}
    row["proof"] = fed_ed25519(sign_key, fed_member_message(gid, row))
    return row, sign_key


def fed_create_group(group_name="viazen-mesh", *, host_state=None, sub_state=None, api=None, start_service=True):
    if FEDSTATE.is_file():
        raise Stop("本机已加入联合聚合组，请直接从菜单 05 → 14 管理。")
    label, endpoint, native_sub_url = fed_local_identity(host_state, sub_state)
    group_id = secrets.token_hex(16)
    self_member, sign_key = fed_new_member(group_id, label, endpoint)
    self_id = self_member["member_id"]
    local_port = fed_choose_local_port() if start_service else 3351
    fed_state = {
        "schema": FED_SCHEMA,
        "group_id": group_id,
        "group_name": (group_name or "viazen-mesh").strip()[:48] or "viazen-mesh",
        "self_id": self_id,
        "sign_key": sign_key,
        "native_sub_url": native_sub_url,
        "local_port": local_port,
        "local_rev": int(self_member["rev"]),
        "members": {self_id: self_member},
        "removed": {},
        "invites": {},
        "legacy_aliases": {},
        "peer_health": {},
    }
    with fed_lock():
        fed_save(fed_state)
    try:
        if start_service:
            ensure_federation_service(fed_state)
        fed_reconcile_local(fed_state, api=api, sub_state=sub_state, publish=True)
    except (Stop, OSError, ValueError):
        FEDSTATE.unlink(missing_ok=True)
        if start_service:
            operation(["systemctl", "disable", "--now", FED_SERVICE], check=False)
            (UNITS / FED_SERVICE).unlink(missing_ok=True)
            operation(["systemctl", "daemon-reload"], check=False)
        raise
    return fed_state


def fed_join_group(invite_token, *, host_state=None, sub_state=None, api=None, start_service=True, timeout=15):
    if FEDSTATE.is_file():
        raise Stop("本机已加入联合聚合组，无需重复加入。")
    inv = fed_parse_invite(invite_token)
    label, endpoint, native_sub_url = fed_local_identity(host_state, sub_state)
    if endpoint == inv["endpoint"]:
        raise Stop("不能使用本机生成的邀请令牌加入自身。")
    local_port = fed_choose_local_port() if start_service else 3351
    with fed_lock():
        if FEDSTATE.is_file():
            raise Stop("本机已加入联合聚合组，无需重复加入。")
        pending = json.loads(FED_JOIN_PENDING.read_text()) if FED_JOIN_PENDING.is_file() else {}
        if (pending.get("invite_id"), pending.get("group_id")) == (inv["invite_id"], inv["group_id"]):
            self_member, sign_key = pending["member"], pending["sign_key"]
        else:
            self_member, sign_key = fed_new_member(inv["group_id"], label, endpoint)
            pending = {"invite_id": inv["invite_id"], "group_id": inv["group_id"],
                       "member": self_member, "sign_key": sign_key}
            atomic(FED_JOIN_PENDING, json.dumps(pending), 0o600)
    self_id = self_member["member_id"]
    status_code, resp = fed_rpc(
        inv["endpoint"],
        "/_viazen_fed/join",
        {
            "group_id": inv["group_id"],
            "invite_id": inv["invite_id"],
            "secret": inv["secret"],
            "member": self_member,
        },
        auth_member=self_id,
        sign_key=sign_key,
        peer_key=inv["verify_key"],
        timeout=timeout,
    )
    if status_code != 200 or not isinstance(resp, dict) or not isinstance(resp.get("state"), dict):
        err = resp.get("error") if isinstance(resp, dict) else None
        if err not in ("invite_used", "invite_expired", "invite_revoked", "member_revoked", "member_limit",
                       "invalid_invite", "group_mismatch", "host_revoked", "member_already_registered"):
            err = "请核对邀请签发端的在线状态和令牌有效期"
        raise Stop(f"联合聚合登记被拒绝（HTTP {status_code}：{err}）。")
    remote_view = fed_validate_state(resp["state"])
    if (remote_view["group_id"] != inv["group_id"] or remote_view["members"].get(self_id) != self_member or
            self_id in remote_view["removed"] or inv["issuer"] not in remote_view["members"] or
            inv["issuer"] in remote_view["removed"]):
        raise Stop("对端返回的联合聚合状态未包含本机身份，已中止。")
    remote_view["invites"] = {}
    fed_state = {
        **remote_view,
        "self_id": self_id,
        "sign_key": sign_key,
        "native_sub_url": native_sub_url,
        "local_port": local_port,
        "local_rev": int(self_member["rev"]),
        "peer_health": {},
    }
    with fed_lock():
        if FEDSTATE.is_file():
            if fed_load()["self_id"] == self_id:
                return fed_load()
            raise Stop("本机已完成另一项联合组登记。")
        fed_save(fed_state)
        FED_JOIN_PENDING.unlink(missing_ok=True)
    if start_service:
        ensure_federation_service(fed_state)
    fed_reconcile_local(fed_state, api=api, sub_state=sub_state, publish=True)
    # Push state to all peers so any peer missed by anchor's async push converges immediately.
    fed_state, _, _ = fed_push_peers(fed_state, timeout=10, reconcile=True, api=api, sub_state=sub_state)
    return fed_state


def fed_remove_member(target_id, *, reason="permanent-removal", api=None, sub_state=None, push=True):
    now = int(time.time())
    with fed_lock():
        state = fed_load()
        if not state:
            raise Stop("本机尚未加入联合聚合组。")
        if state["self_id"] not in state["members"]:
            raise Stop("已移除成员不能管理联合组。")
        if target_id == state["self_id"]:
            raise Stop("请由另一台有效成员发起对本机的永久移除，确保撤销由继续在线的成员保存。")
        if target_id not in (state.get("members") or {}):
            raise Stop("未在有效成员名单中找到该成员。")
        state["members"].pop(target_id, None)
        state.setdefault("removed", {})[target_id] = {
            "removed_at": now,
            "removed_by": state["self_id"],
            "reason": reason[:128],
        }
        fed_save(state)
    reconcile_res = fed_reconcile_local(state, api=api, sub_state=sub_state, publish=True)
    failed = []
    if push and state["self_id"] in state["members"]:
        state, failed, _ = fed_push_peers(state, timeout=10, reconcile=True, api=api, sub_state=sub_state)
    return state, failed, reconcile_res


def fed_filter_recovery(store, exported, saved, roster, *, deferred=None):
    # Keep only caches tied to an identity confirmed by a live peer.
    validate_substore_export(exported)
    old_slugs = fed_member_slugs(saved)
    live = roster["members"] if roster else {}
    owners = store.get("fed_source_owners", {})
    trusted = {"vps-fed-" + slug for mid, slug in old_slugs.items()
               if mid in live and owners.get("vps-fed-" + slug) == mid}
    discard = set(store.get("fed_managed_sources", [])) - trusted
    exported["subs"] = [row for row in exported["subs"] if row["name"] not in discard]
    dropped = set()
    for row in exported["collections"]:
        original = row["subscriptions"]
        row["subscriptions"] = [name for name in original if name not in discard]
        if original and not row["subscriptions"]:
            dropped.add(row["name"])
    # For verified live collections dropped only because an older backup lacked fed_source_owners,
    # never load unverified cache, but preserve their secret & share tokens until live nodes load.
    live_cols = set()
    if roster:
        live_slugs = fed_member_slugs(roster)
        live_cols = {"viazen-all", *(f"viazen-{slug}" for slug in live_slugs.values())}
        live_cols.update(aname for aname, mids in roster.get("legacy_aliases", {}).items()
                         if all(mid in live_slugs for mid in mids))
    preserved_cols = dropped & live_cols
    if deferred is not None and preserved_cols:
        pub_cols = (store.get("publication") or {}).get("collections") or {}
        deferred["collections"] = {name: dict(pub_cols[name]) for name in preserved_cols if name in pub_cols}
        deferred["tokens"] = [dict(row) for row in exported.get("tokens", [])
                              if row.get("type") == "col" and row.get("name") in preserved_cols]
    exported["collections"] = [row for row in exported["collections"] if row["name"] not in dropped]
    for name in dropped:
        (store.get("publication") or {}).get("collections", {}).pop(name, None)
    exported["tokens"] = [row for row in exported.get("tokens", [])
                          if row["name"] not in (discard if row["type"] == "sub" else dropped)]


def fed_recovery_roster(fed_restore):
    fed_state = fed_validate_state(fed_restore)
    self_id = fed_state.get("self_id")
    if self_id not in fed_state["members"] or self_id in fed_state["removed"]:
        raise Stop("备份中的本机身份已移除或缺失。")
    challenge = secrets.token_bytes(32)
    if not fed_state.get("sign_key") or not fed_ed25519(
            fed_state["members"][self_id]["verify_key"], challenge, fed_ed25519(fed_state["sign_key"], challenge)):
        raise Stop("备份私钥与成员身份不匹配。")
    peers = {mid: row for mid, row in fed_state["members"].items() if mid != self_id}
    fed_state["invites"] = {}
    peers_accepted = set()
    revoked = False
    deadline = time.monotonic() + 30
    for peer_id, peer in peers.items():
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        try:
            status, response = fed_rpc(peer["endpoint"], "/_viazen_fed/sync",
                                       {"state": fed_sync_view(fed_state), "read_only": True},
                                       auth_member=self_id, sign_key=fed_state["sign_key"],
                                       peer_key=peer["verify_key"], timeout=min(5, remaining))
            if status != 200:
                revoked |= status == 403 and isinstance(response, dict) and response.get("revocation_verified", False)
                continue
            remote = fed_validate_state(response["state"])
            if (remote["group_id"] != fed_state["group_id"] or peer_id not in remote["members"] or
                    self_id not in remote["members"] or peer_id in remote["removed"]):
                continue
            if not peers_accepted:
                # The old snapshot cannot nominate additional members or restore old aliases.
                fed_state["members"] = {}
                fed_state["legacy_aliases"] = {}
                fed_state["alias_versions"] = {}
            fed_state, _ = fed_merge_state(fed_state, remote)
            peers_accepted.add(peer_id)
        except (Stop, OSError, ValueError, KeyError, TypeError, http.client.HTTPException):
            continue
    if revoked or self_id in fed_state["removed"] or self_id not in fed_state["members"]:
        raise Stop("备份中的成员身份已永久移除。请由现行成员发出新邀请。")
    if not (peers_accepted & fed_state["members"].keys()):
        raise FedPeersUnreachable("无法从备份中的在线成员核实现行撤销状态，联合恢复未启用。")
    return fed_state


def fed_restore_state(fed_restore, target_state, sub_state):
    return fed_activate_recovery(fed_recovery_roster(fed_restore), target_state, sub_state)


def fed_activate_recovery(fed_state, target_state, sub_state, *, deferred=None):
    self_id = fed_state["self_id"]
    if self_id and self_id in fed_state.get("members", {}):
        label, endpoint, native_sub_url = fed_local_identity(target_state, sub_state)
        row = fed_state["members"][self_id]
        fed_state["native_sub_url"] = native_sub_url
        # Always advance rev on recovery so any stale simultaneous clone of the same private key self-fences.
        row["label"] = label
        row["endpoint"] = endpoint
        row["rev"] = int(row.get("rev", 1)) + 1
        row["updated_at"] = max(int(time.time()), int(row.get("updated_at", 0)) + 1)
        row["proof"] = fed_ed25519(fed_state["sign_key"], fed_member_message(fed_state["group_id"], row))
        fed_state["local_rev"] = row["rev"]
        fed_state.pop("superseded_rev", None)
    if "local_port" not in fed_state or fed_state["local_port"] in used_ports():
        fed_state["local_port"] = fed_choose_local_port()
    if deferred and deferred.get("collections") and sub_state.get("publication"):
        pub_cols = sub_state["publication"].setdefault("collections", {})
        for cname, crec in deferred["collections"].items():
            if cname not in pub_cols:
                pub_cols[cname] = {**crec, "enabled": False}
        sub_state["fed_publish_pending"] = True
        atomic(SUBSTATE, json.dumps(sub_state))
    with fed_lock():
        fed_save(fed_state)
    ensure_federation_service(fed_state)
    fed_reconcile_local(fed_state, sub_state=sub_state, publish=True)
    if deferred and deferred.get("tokens"):
        api = SubStore(sub_state)
        live_subs = {row["name"] for row in api.call("/api/subs")}
        live_cols = {row["name"] for row in api.call("/api/collections")}
        return restore_substore_tokens(api, {"tokens": deferred["tokens"]}, live_subs, live_cols)
    return fed_state


def fed_retire_legacy():
    """Require fresh, operator-approved enrollment without trusting an RC.6 key."""
    with fed_lock():
        journal_path = FED_LEGACY_JOURNAL if FED_LEGACY_JOURNAL != Path("/etc/viazen/fed-legacy-migration.json") else BASE / "fed-legacy-migration.json"
        if journal_path.is_file():
            # Resume or roll back an interrupted RC.6 migration using its persisted checkpoint.
            checkpoint = json.loads(journal_path.read_text())
            sub = json.loads(SUBSTATE.read_text())
            api = SubStore(sub)
            if not FEDSTATE.is_file():
                journal_path.unlink(missing_ok=True)
                return
            if not confirm("检测到未完成的 RC.6 联合身份迁移。继续停用旧认证并完成迁移？（选否将回退原 RC.6 状态）"):
                for route, snap in reversed(list(checkpoint.get("snapshots", {}).items())):
                    api.call(route, "PATCH", snap)
                atomic(SUBSTATE, base64.b64decode(checkpoint["substate_b64"]))
                if checkpoint.get("was_active"):
                    operation(["systemctl", "enable", "--now", FED_SERVICE], check=False)
                journal_path.unlink(missing_ok=True)
                raise Stop("已取消并回退未完成的旧联合身份迁移。")
            for route in checkpoint.get("snapshots", {}):
                fed_clear_source(api, route.rsplit("/", 1)[1])
            operation(["systemctl", "disable", "--now", FED_SERVICE], check=False)
            sub["fed_legacy_collections"] = list(checkpoint.get("legacy_collections", []))
            sub["fed_publish_pending"] = True
            atomic(SUBSTATE, json.dumps(sub))
            FEDSTATE.unlink(missing_ok=True)
            journal_path.unlink(missing_ok=True)
            print("已续接完成旧联合认证停用。请在 05 → 14 创建新组或接受新邀请。")
            return
        raw = json.loads(FEDSTATE.read_text())
        if raw.get("schema") != 1:
            raise Stop("仅支持重新登记旧版联合组。")
        if raw.get("self_id") in raw.get("removed", {}) or raw.get("self_id") not in raw.get("members", {}):
            raise Stop("原身份已移除或不在成员表内。请联系现行成员进行独立授权。")
        if not confirm("旧版共享凭据无法证明成员身份。停用本机旧联合认证，保留业务并用新邀请重新登记"):
            raise Stop("已取消联合身份迁移。")
        was_active = active(FED_SERVICE)
        original = SUBSTATE.read_bytes()
        sub = json.loads(original)
        api = SubStore(sub)
        snapshots = {}
        for name in sub.get("fed_managed_sources", []):
            if not name.startswith("vps-fed-") or not SUB_SLUG.fullmatch(name):
                raise Stop("旧联合来源归属异常，已停止迁移。")
            route = "/api/sub/" + name
            snapshots[route] = api.call(route)
        legacy_cols = list(sub.get("fed_managed_collections", []))
        atomic(journal_path, json.dumps({
            "was_active": was_active,
            "substate_b64": base64.b64encode(original).decode("ascii"),
            "snapshots": snapshots,
            "legacy_collections": legacy_cols,
        }), 0o600)
        changed = []
        try:
            operation(["systemctl","disable","--now",FED_SERVICE])
            sub["fed_legacy_collections"] = legacy_cols
            for route in snapshots:
                changed.append(route)
                fed_clear_source(api, route.rsplit("/", 1)[1])
            sub["fed_publish_pending"] = True
            atomic(SUBSTATE, json.dumps(sub))
            FEDSTATE.unlink()
            journal_path.unlink(missing_ok=True)
        except (OSError, Stop, ValueError, http.client.HTTPException, KeyboardInterrupt):
            if FEDSTATE.exists():
                for route in reversed(changed):
                    api.call(route, "PATCH", snapshots[route])
                atomic(SUBSTATE, original)
                if was_active:
                    operation(["systemctl","enable","--now",FED_SERVICE],check=False)
                journal_path.unlink(missing_ok=True)
            raise
    print("本机旧联合认证已停用。请在 05 → 14 创建新组或接受新邀请，逐台停用旧版联合认证。")


def fed_extra_all_sources_list(sub, existing_subs=None, *, forbidden=None):
    """Return deduplicated explicitly authorized extra source names for viazen-all."""
    blocked = set(forbidden or ())
    result = []
    seen = set()
    for item in (sub.get("fed_extra_all_sources") or ()):
        if not isinstance(item, str):
            continue
        name = item.strip()
        if not name or name in seen or name in blocked or name.startswith("vps-fed-"):
            continue
        if existing_subs is not None and name not in existing_subs:
            continue
        seen.add(name)
        result.append(name)
    return result


def fed_set_extra_all_sources(sub_state, api, *, add=(), remove=(), reconcile=True):
    """Explicitly authorize or revoke additional non-federation sources included in viazen-all."""
    sub = sub_state if sub_state is not None else json.loads(SUBSTATE.read_text())
    existing_subs = {row["name"] for row in api.call("/api/subs")}
    managed_blocked = set(sub.get("fed_managed_sources") or ()) | {(sub.get("bridge") or {}).get("source") or ""}
    current_extra = fed_extra_all_sources_list(sub, forbidden=managed_blocked)
    removed_set = {str(x).strip() for x in remove if str(x).strip()}
    updated = [x for x in current_extra if x not in removed_set]
    for raw in add:
        name = str(raw).strip()
        if not name or not SUB_SLUG.fullmatch(name):
            raise Stop(f"附加来源名称无效：{name}")
        if name.startswith("vps-fed-") or name in managed_blocked:
            raise Stop(f"来源 {name} 属于联合受管或本机默认来源，无需作为附加来源。")
        if name not in existing_subs:
            raise Stop(f"Sub-Store 中未找到来源 {name}，请先创建该来源后再授权加入 viazen-all。")
        if name not in updated:
            updated.append(name)
    if updated:
        sub["fed_extra_all_sources"] = updated
    else:
        sub.pop("fed_extra_all_sources", None)
    if sub_state is None or SUBSTATE.is_file():
        atomic(SUBSTATE, json.dumps(sub))
    if reconcile and FEDSTATE.is_file():
        cur_fed = fed_load()
        if cur_fed:
            fed_reconcile_local(cur_fed, api=api, sub_state=sub, publish=bool(sub.get("publication")))
    return updated


def fed_diagnostics(sub_state):
    state = fed_load()
    if not state:
        print("当前为独立部署模式（未加入联合聚合组）。")
        return
    print(f"联合聚合组：{state['group_name']} · Group ID {state['group_id']}")
    if state.get("superseded_rev"):
        print(f"警告：检测到同私钥更新代次实例（rev={state['superseded_rev']} > 本机 rev={state.get('local_rev', 1)}），本机已自动隔离联合同步与原生输出；请停用旧实例避免冲突。")
    print(f"守护服务 {FED_SERVICE}：{'运行中' if active(FED_SERVICE) else '未运行'} · 回环端口 127.0.0.1:{state['local_port']}")
    slugs = fed_member_slugs(state)
    print(f"有效成员 {len(state['members'])} 个 · 永久移除墓碑 {len(state['removed'])} 条")
    health = state.get("peer_health") or {}
    for mid, slug in slugs.items():
        m = state["members"][mid]
        tag = "（本机）" if mid == state["self_id"] else ""
        h = health.get(mid) or {}
        if mid == state["self_id"]:
            st_txt = "本机主控无关（无永久主节点）"
        elif h.get("last_ok"):
            st_txt = f"最近成功 {time.strftime('%Y-%m-%d %H:%M:%S', time.localtime(h['last_ok']))} · 连续失败 {h.get('failures',0)}"
        elif h.get("last_error"):
            st_txt = f"未连通（{h['last_error']}）"
        else:
            st_txt = "尚未探测"
        print(f"  - {slug} [{mid[:8]}]{tag} · {m['endpoint']} · {st_txt}")
    extra_all = fed_extra_all_sources_list(sub_state)
    print("viazen-all 显式附加来源：", "、".join(extra_all) if extra_all else "无（可通过 05 → 14 → 10 授权附加非联合来源）")
    pub = sub_state.get("publication") or {}
    if pub.get("domain") and pub.get("port"):
        try:
            ctx = FED_SSL_CONTEXT if FED_SSL_CONTEXT is not None else ssl.create_default_context()
            with ctx.wrap_socket(socket.create_connection(("127.0.0.1", pub["port"]), timeout=6), server_hostname=pub["domain"]) as sock:
                sock.sendall(f"GET /_viazen_fed/sync HTTP/1.1\r\nHost: {url_host(pub['domain'])}:{pub['port']}\r\nConnection: close\r\n\r\n".encode("ascii"))
                reply = http.client.HTTPResponse(sock)
                reply.begin()
                print(f"本机 Nginx /_viazen_fed/sync GET 隔离检测：HTTP {reply.status}（预期 405）")
        except (OSError, ssl.SSLError, http.client.HTTPException) as exc:
            print("本机 Nginx /_viazen_fed/sync 检测异常：", exc)


def federation_menu(sub_state, api):
    print("\n多 VPS 联合聚合管理（无永久主节点 · 自动双向同步）")
    state = fed_load() if FEDSTATE.is_file() else None
    if not state and STATE.is_file() and fed_nat_cfg_valid(current().get("fed_nat")):
        print("检测到原联邦状态已缺失的 NAT 入口；需先本地清理。")
        fed_nat_menu()
        return
    if not state:
        print("当前状态：独立部署（仅本机聚合）")
        choice = menu_choice("1 创建联合聚合组，2 加入已有联合聚合组，0 返回", range(3), 0)
        if choice == "0":
            return
        if choice == "1":
            gname = ask("联合聚合组名称", "viazen-mesh")
            fed_state = fed_create_group(gname, sub_state=sub_state, api=api)
            print(f"已创建联合聚合组 {fed_state['group_name']}（Group ID：{fed_state['group_id']}）。")
            print("已自动发布稳定全部成员联合集合 viazen-all（后续增减成员时地址与密钥不变）。")
            if confirm("现在生成首个一次性加入邀请令牌（30 分钟有效）"):
                with fed_lock():
                    cur = fed_load()
                    tok, iid, exp = fed_create_invite(cur)
                    fed_save(cur)
                print(f"\n一次性邀请令牌（有效期至 {time.strftime('%Y-%m-%d %H:%M:%S', time.localtime(exp))}，使用一次即失效）：")
                print(tok)
                print("请在新 VPS 的菜单 01 或菜单 05 → 14 → 2 粘贴此令牌即可自动双向登记。")
        elif choice == "2":
            token = getpass.getpass("粘贴已有成员生成的一次性邀请令牌（不回显）：").strip()
            fed_state = fed_join_group(token, sub_state=sub_state, api=api)
            slugs = fed_member_slugs(fed_state)
            print(f"已加入联合聚合组 {fed_state['group_name']}！当前成员：{', '.join(slugs.values())}")
            print("成员已登记。本机将持续校准对端来源与联合集合，详情可从联合诊断查看。")
        return
    slugs = fed_member_slugs(state)
    print(f"当前联合组：{state['group_name']} · 成员 {len(state['members'])} 台（{', '.join(slugs.values())}）· 守护 {'运行中' if active(FED_SERVICE) else '未运行'}")
    choice = menu_choice("1 查看成员与同步状态，2 生成一次性加入邀请，3 立即全组同步，4 永久移除成员，5 刷新核对集合格式，6 查看联合链接及二维码，7 撤销未使用邀请，8 联合诊断，9 创建指定成员组合，10 管理 viazen-all 显式附加来源，11 IPv4 NAT 联邦入口，0 返回", range(12), 0)
    if choice == "0":
        return
    if choice == "1" or choice == "8":
        fed_diagnostics(sub_state)
    elif choice == "9":
        if len(slugs) < 2:
            raise Stop("指定成员组合至少需要两台成员。")
        by_slug = {slug: mid for mid, slug in slugs.items()}
        supplied = ask("输入成员标签，以空格分隔（可选：" + "、".join(by_slug) + "）").lower().split()
        if len(set(supplied)) < 2 or any(slug not in by_slug for slug in supplied):
            raise Stop("请选择至少两个当前有效的不同成员。")
        name = ask("集合名，例如 viazen-combined").lower()
        if not SUB_SLUG.fullmatch(name) or name in {"viazen-all", *(f"viazen-{slug}" for slug in by_slug)}:
            raise Stop("集合名无效或与成员自带集合重名。")
        with fed_lock():
            cur = fed_load()
            members = sorted({by_slug[slug] for slug in supplied})
            if cur["self_id"] not in cur["members"] or any(mid not in cur["members"] for mid in members):
                raise Stop("联合成员名单已变化，请重新选择。")
            if name in cur["legacy_aliases"]:
                if not confirm("更新已有组合的成员范围并保留原链接及授权"):
                    return
                versions = cur.setdefault("alias_versions", {})
                versions[name] = versions.get(name, 1) + 1
            managed = set(sub_state.get("fed_managed_collections") or [])
            if name not in managed and any(row["name"] == name for row in api.call("/api/collections")):
                raise Stop("该名称已被独立聚合集合使用。")
            cur["legacy_aliases"][name] = members
            fed_save(cur)
        fed_sync_now(force_reconcile=True, api=api, sub_state=sub_state)
    elif choice == "2":
        ttl_min = ask("邀请有效期（分钟，5-120）", "30")
        if not re.fullmatch(r"[0-9]{1,3}", ttl_min) or not 5 <= int(ttl_min) <= 120:
            raise Stop("邀请有效期须在 5 至 120 分钟之间。")
        with fed_lock():
            cur = fed_load()
            tok, iid, exp = fed_create_invite(cur, ttl=int(ttl_min) * 60)
            fed_save(cur)
        print(f"\n一次性邀请令牌（ID {iid}，有效期至 {time.strftime('%Y-%m-%d %H:%M:%S', time.localtime(exp))}）：")
        print(tok)
        print("该令牌仅限单台新 VPS 使用一次，使用后自动作废。")
    elif choice == "3":
        cur = fed_sync_now(force_reconcile=True, api=api, sub_state=sub_state)
        print(f"本轮同步与本地集合校准已执行。当前记录成员：{', '.join(fed_member_slugs(cur).values())}。各对端状态请查看联合诊断。")
    elif choice == "4":
        ordered = list(slugs.items())
        for idx, (mid, slug) in enumerate(ordered, 1):
            mark = "（本机）" if mid == state["self_id"] else ""
            print(f"{idx}. {slug} [{mid[:8]}]{mark} · {state['members'][mid]['endpoint']}")
        pick = ask("输入要永久移除的成员编号")
        if not re.fullmatch(r"[1-9][0-9]*", pick) or not 1 <= int(pick) <= len(ordered):
            raise Stop("成员编号无效。")
        target_id, target_slug = ordered[int(pick) - 1]
        if target_id == state["self_id"]:
            raise Stop("请从另一台有效成员发起对本机的永久移除。")
        if not confirm(f"确认永久移除成员 {target_slug} [{target_id[:8]}]？本机立即拒绝原身份，其余成员在接收撤销记录后拒绝"):
            return
        cur, failed, res = fed_remove_member(target_id, api=api, sub_state=sub_state, push=True)
        print(f"已永久移除 {target_slug}。本机已清理集合：{', '.join(res.get('removed_collections') or ['无'])}；保留剩余成员订阅地址与密钥不变。")
        if failed:
            print(f"提示：有 {len(failed)} 台成员当前离线，待其恢复上线后将自动接收移除墓碑。")
    elif choice == "5":
        cols = list(sub_state.get("fed_managed_collections") or ["viazen-all"])
        for col in cols:
            print(f"\n--- 核对联合集合 {col} ---")
            try:
                inspect_aggregate_formats(api, col)
            except (Stop, OSError, ValueError) as exc:
                print(f"集合 {col} 核对提示：{exc}")
    elif choice == "6":
        pub = json.loads(SUBSTATE.read_text()).get("publication", {})
        cols = [c for c, item in (pub.get("collections") or {}).items() if item.get("enabled")]
        if not cols:
            raise Stop("当前无已发布的正式聚合集合。")
        name = cols[0] if len(cols) == 1 else ask("选择集合：" + "、".join(cols), "viazen-all" if "viazen-all" in cols else cols[0])
        if name not in cols:
            raise Stop("集合未发布。")
        if confirm("在当前可信终端显示正式聚合私密地址与二维码"):
            show_aggregate(pub, name)
    elif choice == "7":
        with fed_lock():
            cur = fed_load()
            count = 0
            for inv in (cur.get("invites") or {}).values():
                if not inv.get("used_by") and not inv.get("revoked"):
                    inv["revoked"] = True
                    count += 1
            fed_save(cur)
        fed_push_peers(cur, timeout=8, reconcile=False)
        print(f"已撤销 {count} 条未使用邀请并通知其余在线成员。")
    elif choice == "11":
        fed_nat_menu()
    elif choice == "10":
        existing_subs = [row["name"] for row in api.call("/api/subs")]
        cur_extra = fed_extra_all_sources_list(sub_state)
        print("当前 viazen-all 显式附加来源：", "、".join(cur_extra) if cur_extra else "无")
        print("本机 Sub-Store 全部来源：", "、".join(existing_subs) if existing_subs else "无")
        act = menu_choice("1 授权新增附加来源，2 移除已授权附加来源，0 返回", range(3), 0)
        if act == "1":
            src = ask("输入要授权纳入 viazen-all 的来源标识（如 vps-tw01）")
            if confirm(f"授权将 {src} 持久纳入本机 viazen-all（保留现有分享链接与脚本处理器）"):
                after = fed_set_extra_all_sources(sub_state, api, add=(src,), reconcile=True)
                print("已更新 viazen-all 显式附加来源：", "、".join(after) or "无")
        elif act == "2":
            if not cur_extra:
                print("当前没有已授权的附加来源。")
            else:
                src = ask("输入要移除的附加来源标识：" + "、".join(cur_extra))
                if src not in cur_extra:
                    raise Stop("该来源不在当前附加来源列表中。")
                if confirm(f"从本机 viazen-all 移除附加来源 {src}（保留原分享链接与脚本处理器）"):
                    after = fed_set_extra_all_sources(sub_state, api, remove=(src,), reconcile=True)
                    print("已更新 viazen-all 显式附加来源：", "、".join(after) or "无")


def switch_default_mihomo_variant(state, api, chosen):
    if chosen not in ("standard", "chain"):
        raise Stop(f"不支持的默认 Mihomo 规则版本：{chosen!r}")
    publication = state.get("publication")
    records = (publication or {}).get("collections") or {}
    enabled = [c for c, rec in records.items() if isinstance(rec, dict) and rec.get("enabled")]
    if publication and enabled:
        if not active("viazen-aggregate.service"):
            raise Stop("检测到正式聚合配置已存在，但 viazen-aggregate.service 未运行，已拒绝切换默认规则版本以避免发布状态与官方分享分裂。请先启动 viazen-aggregate.service 后再切换。")
        if not state.get("owned") or not active("viazen-substore.service") or not active("viazen-substore-guard.service"):
            raise Stop("受管 Sub-Store 或出口保护服务未处于运行状态，无法安全同步默认规则版本。")
        substore_publish(state, api, batch={"publish": enabled}, mihomo_variant=chosen)
        return chosen
    if not state.get("owned") or not SUBDATA.is_dir():
        raise Stop("当前 Sub-Store 非本机受管实例或数据目录未就绪，无法安全切换默认规则版本。")
    sub_before = SUBSTATE.read_bytes() if SUBSTATE.is_file() and not SUBSTATE.is_symlink() else None
    vpath = share_mihomo_variant_path()
    v_before = (vpath.read_bytes(), vpath.stat().st_mode & 0o777) if vpath.is_file() and not vpath.is_symlink() else None
    updated = dict(state)
    updated["mihomo_variant"] = chosen
    if isinstance(updated.get("publication"), dict):
        updated["publication"] = {**updated["publication"], "mihomo_variant": chosen}
    try:
        atomic(SUBSTATE, json.dumps(updated))
        sync_share_mihomo_variant(chosen)
    except (Stop, OSError, ValueError):
        if sub_before is not None:
            atomic(SUBSTATE, sub_before)
        if v_before is not None:
            atomic(vpath, *v_before)
        else:
            vpath.unlink(missing_ok=True)
        raise
    state["mihomo_variant"] = chosen
    if isinstance(state.get("publication"), dict):
        state["publication"] = updated["publication"]
    return chosen


def substore_info():
    require_root()
    print("Sub-Store 聚合中心")
    choice=menu_choice("1 安装，2 连接现有，3 添加来源，4 合并集合，5 验证刷新，6 管理，7 发布私密 HTTPS，8 删除来源，9 添加同机 S-UI，10 独立 HTTPS 后台，11 查看正式聚合链接及二维码，12 后台网页加载诊断，13 原同机来源即时刷新，14 多 VPS 联合聚合管理，15 切换默认 Mihomo 规则版本，0 返回",range(16),0)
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
        inspect_aggregate_formats(api,name)
    elif choice=="6":
        for row in api.call("/api/subs"):
            print(row["name"])
        if confirm("在当前可信 SSH 终端显示后台接入信息"):
            if STATE.exists() and (entry:=current().get("store_admin")):
                show_store_admin(entry,state)
                if (STORE_ADMIN_PASSWORD.is_file() and not STORE_ADMIN_PASSWORD.is_symlink() and
                        STORE_ADMIN_PASSWORD.stat().st_uid==0 and not STORE_ADMIN_PASSWORD.stat().st_mode&0o077 and
                        sys.stdin.isatty() and confirm("在未录屏的可信终端显示一次性保存的 Sub-Store 首次密码")):
                    print("独立账号 viazen-store，密码",STORE_ADMIN_PASSWORD.read_text().strip())
                    if confirm("已保存密码，清除本机临时记录"):
                        STORE_ADMIN_PASSWORD.unlink()
            print(f"使用 ssh -NT -L {state['port']}:127.0.0.1:{state['port']} 用户@服务器")
            print(f"网页 http://127.0.0.1:{state['port']}/ ，本机 API 前缀 /{state['prefix']}")
            pub=state.get("publication",{})
            for name,item in pub.get("collections",{}).items():
                if item.get("enabled"):
                    labels=list(dict.fromkeys(["uri","uri-base64","mihomo","mihomo-standard","mihomo-chain","mihomo-provider","shadowrocket-conf","substore-json",*item.get("formats",[])]))
                    for label in labels:
                        print(name,label,aggregate_url(pub,name,label))
    elif choice=="7":
        substore_publish(state,api)
    elif choice=="9":
        substore_local_bridge(state,api)
    elif choice=="10":
        substore_admin(current(),state)
    elif choice=="12":
        substore_web_diagnostics(state)
    elif choice=="13":
        if confirm("仅调整受管同机来源即时刷新及受管旧自建 VPS 来源 Naive 转换（保留原缓存策略、地址、集合、自定义规则与第三方来源）"):
            if state.get("bridge"):
                refresh_local_source(state,api,current())
            upgraded,skipped,unmanaged=upgrade_substore_sources(api,state)
            print("受管自建来源继承完成。已更新：",",".join(upgraded) or "无","；已就绪：",",".join(skipped) or "无")
            if unmanaged:
                print("已跳过非 ViaZen 受管或用户自定义同名来源（保持原样）：",",".join(unmanaged))
    elif choice=="14":
        federation_menu(state,api)
    elif choice=="15":
        publication=state.get("publication") or {}
        cur_v=normalize_mihomo_variant(publication.get("mihomo_variant") or state.get("mihomo_variant"),"standard")
        if not publication and not state.get("mihomo_variant") and share_mihomo_variant_path().is_file():
            cur_v=normalize_mihomo_variant(share_mihomo_variant_path().read_text(),"standard")
        print("当前默认 Mihomo 规则版本：", "Chain 链式增强版（推荐）" if cur_v=="chain" else "Standard 标准分流版")
        print("说明：/mihomo-standard、/mihomo-chain 与 /mihomo-provider 始终同时保留，此设置仅决定 /mihomo 与官方分享默认输出版本。")
        sel=menu_choice("选择默认版本：1 Standard 标准分流版；2 Chain 链式增强版（推荐）；0 返回",range(3),0)
        if sel=="0":
            return
        chosen="standard" if sel=="1" else "chain"
        switch_default_mihomo_variant(state,api,chosen)
        print("已切换默认 Mihomo 规则版本为：", "Chain 链式增强版" if chosen=="chain" else "Standard 标准分流版", "（原有订阅链接与密钥保持不变）。")
    elif choice=="11":
        publication=state.get("publication",{})
        records=publication.get("collections",{})
        names=[name for name,item in records.items() if item.get("enabled")]
        if not names or not active("viazen-aggregate.service"):
            raise Stop("没有正在运行的正式聚合下载。")
        name=names[0] if len(names)==1 else ask("选择已发布集合："+"、".join(names))
        if name not in names:
            raise Stop("集合未发布。")
        try:
            check_public_subscription(aggregate_url(publication,name,"uri"),dns_addresses(publication["domain"]))
        except Stop as error:
            print("当前服务器未能复验该下载。请从目标客户端所在网络核对。",error)
        if confirm("在当前可信终端显示正式聚合的私密地址和二维码"):
            show_aggregate(publication,name)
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
            if name in (state.get("managed_vps_sources") or []):
                state["managed_vps_sources"]=[item for item in state["managed_vps_sources"] if item!=name]
                atomic(SUBSTATE,json.dumps(state))
            print("来源已删除。")


def overview(state,*,ssh_instructions=True):
    status()
    print("服务器地址",state["address"])
    if state.get("public") and not state.get("staged") and active("s-ui.service") and active("viazen-guard.service"):
        print("核心服务及原生 HTTPS 订阅已通过本机检查。")
    print("固定组件 S-UI",SUI_VERSION,"sing-box",CORE_VERSION)
    print("防火墙", "默认拒绝" if state.get("strict_firewall") else "项目端口隔离",
          "防护服务", "运行" if active("viazen-guard.service") else "异常")
    if isinstance(state.get("nat_ipv4"), dict) and state["nat_ipv4"].get("enabled"):
        print("NAT IPv4 入站兼容", f"已启用（TCP={state['nat_ipv4'].get('tcp', [])}，UDP={state['nat_ipv4'].get('udp', [])}）")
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
    if ssh_instructions:
        panel_info(state,authorization=False)
    if gate:=state.get("remote_panel"):
        print("HTTPS 后台",f"https://{gate['domain']}:{gate['port']}/{state['panel_path']}/")
    if SUBSTATE.is_file():
        sub=json.loads(SUBSTATE.read_text())
        print("Sub-Store 经 SSH 隧道访问",f"http://127.0.0.1:{sub['port']}/","管理前缀见菜单 05 → 6")
        if entry:=state.get("store_admin"):
            print("Sub-Store HTTPS 管理",f"https://{entry['domain']}:{entry['port']}/","完整地址见菜单 05 → 6")
        print("已配置集合",list(sub.get("publication",{}).get("collections",{})))
    print("订阅", "菜单 03 查看私密 HTTPS" if state.get("public") else "尚无可信 HTTPS；菜单 03 查看轻量节点 URI，二维码见官方面板")
    if state.get("public"):
        print("网页订阅：S-UI 客户端列表 → 二维码 → 点击对应的订阅二维码复制；链接页可复制单节点。")
    print("账号维护见菜单 04，SSH 和端口见菜单 08。请在云安全组核对上列节点端口。")
    if state.get("certificate_source"):
        print(output(["openssl","x509","-in",CERTS/"fullchain.pem","-noout","-enddate"]))
        renew_check(state)


def delivery_plan_status(state,sockets,services,sub):
    task=state.get("wizard",{})
    if modes:=task.get("modes"):
        missing=list(missing_plan(state,modes))
        if missing:
            print("[待续接]", "、".join(missing),"· 见 01")
    selected=set(task.get("roles",[]))
    nodes=state.get("access",{}).values()
    shown=False
    for role in ENTRY_NAMES:
        if role=="direct":
            continue
        items=[item for item in nodes if item["role"]==role]
        if not items and role not in selected:
            continue
        ready=services["S-UI"] and bool(items) and all(delivery_listener_ready(item,sockets) for item in items)
        print(ENTRY_NAMES[role],"[本机已就绪]" if ready else "[待处理]","· 见 06")
        shown=True
    if task and not shown:
        print("追加入口 [未选择]")
    for title,planned,configured,unit,menu in (
            ("S-UI HTTPS 后台",task.get("admin"),state.get("native_admin") or state.get("remote_panel"),
             "s-ui.service" if state.get("native_admin") else "viazen-remote-panel.service","04 → 3"),
            ("Sub-Store HTTPS 后台",task.get("store_admin"),state.get("store_admin"),STORE_ADMIN_SERVICE,"05 → 10")):
        if planned or configured:
            listening=configured and ("tcp",configured.get("port",state.get("panel_port"))) in sockets
            print(title,"[本机已就绪]" if listening and active(unit) else "[待处理]","· 见",menu)
    if task.get("substore"):
        print("计划内 Sub-Store", "[本机已就绪]" if sub and services["Sub-Store"] else "[待处理]", "· 见 05")
    if plan:=task.get("aggregate"):
        print("计划集合",plan["collection"],"[本机已就绪]" if published_aggregate(plan) else "[待处理]","· 见 05 → 11")


def delivery_listener_ready(item,sockets):
    types=("tcp","udp") if item["transport"]=="both" else (item["transport"],)
    return all((kind,item["port"]) in sockets for kind in types)


def delivery_center(state):
    print(f"ViaZen {RELEASE} · {state['label'].upper()} · {'、'.join(selected_addresses(state))}")
    print("节点域名",state["domain"],"订阅域名",sub_host(state),"部署阶段",deployment_stage(state))
    sockets=listeners()
    for tag,item in state.get("access",{}).items():
        ready=delivery_listener_ready(item,sockets)
        print(tag,item["transport"].upper(),item["port"],"[已监听]" if ready else "[需检查监听]")
    print("已登记节点",len(state.get("plan",{})),"· 公网实际业务请在客户端验证")
    port_drifts=check_port_consistency(state,sockets=sockets)
    if port_drifts:
        print(f"[端口差异] 检测到 {len(port_drifts)} 处 S-UI 实际端口与 ViaZen 记录/防火墙不一致（见 04 → 4）。")
    services={key:active(unit) for key,unit in (("S-UI","s-ui.service"),("基础防护","viazen-guard.service"),
                                              ("Sub-Store","viazen-substore.service"))}
    for key,running in services.items():
        print(key,"[运行中]" if running else "[未运行]")
    mode="官方原生 HTTPS" if state.get("native_admin") else (
        "Nginx 白名单" if state["remote_panel"].get("network") else "Nginx 双层认证") if state.get("remote_panel") else "仅 SSH"
    print("后台认证",mode,"· 密码修改与重置 04 → 2")
    print("官方订阅","[已交付]" if state.get("public") else "[待可信 HTTPS]")
    print("兼容订阅","[待同步]" if state.get("xray_sync_pending") else
          "[已交付]" if state.get("xray_verified") else "[未交付]")
    if state.get("staged"):
        print("[隔离中] 上次节点批次需要核对，见 11 → 4。")
    sub=json.loads(SUBSTATE.read_text()) if SUBSTATE.is_file() else {}
    delivery_plan_status(state,sockets,services,sub)
    publication=sub.get("publication",{})
    collections=[k for k,v in publication.get("collections",{}).items() if v.get("enabled")]
    print("正式聚合", "、".join(collections) if collections and active("viazen-aggregate.service") else "[未就绪]")
    choice=menu_choice("1 后台地址与账号；2 普通／兼容订阅、单节点及二维码；3 聚合订阅及二维码；0 返回",range(4),0)
    if choice=="0":
        return
    if not sys.stdin.isatty():
        raise Stop("请在可信 SSH 终端查看私密交付。")
    if choice=="2":
        show_links(state,select=True)
    elif choice=="3":
        if not collections or not active("viazen-aggregate.service"):
            raise Stop("没有就绪的正式聚合入口。")
        for number,name in enumerate(collections,1):
            print(number,name)
        if len(collections)==1:
            name=collections[0]
        else:
            selected=int(menu_choice("选择集合编号，0 返回",range(len(collections)+1),0))
            if not selected:
                return
            name=collections[selected-1]
        if confirm("在当前可信终端显示私密聚合订阅和二维码"):
            show_aggregate(publication,name)
    elif confirm("在未录屏的可信终端显示后台私密路径和初始凭据"):
        panel_info(state,authorization=False)
        reveal_initial(state)
        if gate:=state.get("remote_panel"):
            print(f"S-UI Nginx 入口 https://{url_host(gate['domain'])}:{gate['port']}/{state['panel_path']}/")
            if not gate.get("network"):
                print("独立外层账号 viazen-gate；密码无法反查，见 04 → 3。")
        if sub and (entry:=state.get("store_admin")):
            show_store_admin(entry,sub)
            if not entry.get("network"):
                password=private_record(STORE_ADMIN_PASSWORD)
                print("独立账号 viazen-store。",("首次密码 "+password.strip()) if password else
                      "首次密码记录不可用。请使用已有密码，维护入口见 05 → 10。")
        elif sub:
            port_number=sub["port"]
            print(f"Sub-Store SSH 入口：ssh -NT -L {port_number}:127.0.0.1:{port_number} 用户@服务器")
            print(f"隧道页面 http://127.0.0.1:{port_number}/?"+urllib.parse.urlencode({"magicpath":sub["prefix"]}))


def private_record(path,*,limit=4096):
    if path.is_symlink() or not path.is_file():
        return None
    info=path.stat()
    if info.st_uid!=0 or info.st_mode&0o077 or info.st_size>limit:
        return None
    return path.read_text()


def initial_admin_record():
    source=(private_record(BASE/"initial-admin") or "").splitlines()
    if len(source)==2 and all(source):
        return tuple(source)
    return None


def admin_request(opener,state,route,form):
    origin=panel_origin(state)
    request=urllib.request.Request(origin+"/"+state["panel_path"]+"/api/"+route,
                                   data=urllib.parse.urlencode(form).encode(),headers={"Origin":origin})
    try:
        with opener.open(request,timeout=10) as reply:
            body=json.loads(reply.read(65536))
    except (ValueError,OSError):
        raise Stop("官方面板账户接口不可用。请先确认 S-UI 和后台证书。") from None
    if not isinstance(body,dict) or body.get("success") is not True:
        raise Stop("官方面板未确认账户或密码。请核对当前账号，必要时用菜单 04 → 2 重置。")


def verify_admin_login(state,name,password):
    admin_request(panel_opener(state,cookies=True),state,"login",{"user":name,"pass":password})


def change_admin(state,name,password,new):
    opener=panel_opener(state,cookies=True)
    admin_request(opener,state,"login",{"user":name,"pass":password})
    admin_request(opener,state,"changePass",{"oldPass":password,"newUsername":name,"newPass":new})
    verify_admin_login(state,name,new)


def reveal_initial(state):
    credentials=initial_admin_record()
    if not credentials:
        print("没有可安全展示的初装记录。当前密码无法从数据库反查。请使用已有密码或到 04 → 2 重置。")
        return
    try:
        verify_admin_login(state,*credentials)
    except Stop as exc:
        print("未展示初装记录，本次无法确认它仍有效。",exc)
        return
    print("S-UI 官方账号",credentials[0],"初始密码",credentials[1])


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
    if not sys.stdin.isatty():
        raise Stop("请在可信 SSH 终端查看。")
    if confirm("在当前 SSH 终端显示经官方登录验证的初始账户"):
        reveal_initial(state)
        if (BASE/"initial-admin").exists() and confirm("已安全保存或已改密，删除此处初始密码记录"):
            (BASE/"initial-admin").unlink()


def cleanup_entry(state):
    if not confirm("仅移除 ViaZen 独立命令入口（面板、数据库和防护规则继续运行）"):
        return
    if str(state.get("certificate_source","")).startswith("viazen-") or active("viazen-acme.timer"):
        raise Stop("当前证书续期依赖该入口，请完成钩子迁移后再移除。")
    SCRIPT.unlink(missing_ok=True)
    print("ViaZen 的系统入口已移除，文件和服务可继续从官方面板维护。")


def entry_options(state,role):
    if role=="cdn" and ":" in state["address"]:
        raise Stop("当前 CDN 严格回源需要 IPv4。仅 IPv6 可选直连或已有 Named Tunnel。")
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
    listen=direct_listen(state) if role=="domain" else "127.0.0.1" if role=="tunnel" else "0.0.0.0"
    entry={"host":name,"port":local_port,"listen":listen}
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


DNS_ROLE_PREFIXES=("sub-","cdn-","admin-","store-","merge-","tunnel-","proxy-")


def server_identity(zone):
    for source,path in (("dmi","/sys/class/dmi/id/product_uuid"),("machine","/etc/machine-id")):
        try:
            raw=uuid.UUID(Path(path).read_text().strip())
        except (OSError,ValueError):
            continue
        if raw.int not in (0,2**128-1):
            return hashlib.sha256(f"viazen-host-v1:{zone}:{source}:{raw.hex}".encode()).hexdigest()[:24]
    raise Stop("系统未提供可用的服务器身份，自动 DNS 已停止。可使用手工 DNS 或高级入口。")


def dns_identity(record):
    comment=record.get("comment") or ""
    marker=re.fullmatch(r"ViaZen [a-z0-9-]+ \| [a-z,-]+ \| host:([0-9a-f]{24})",comment)
    return marker[1] if marker else ""


def region_label(region,zone,token,*,address,address6=None,identity,clean=False):
    route=cf_route(zone,token)
    tagged=cloudflare(token,"GET",route+"?"+urllib.parse.urlencode(
        {"comment.contains":" | host:"+identity,"per_page":100}))
    requested={ip_identity(value) for value in (address,address6) if value}
    by_address=[cloudflare(token,"GET",route+"?"+urllib.parse.urlencode(
        {"type":"AAAA" if value.version==6 else "A","content.exact":str(value),"per_page":100}))
        for value in sorted(requested,key=lambda item:item.version)]
    if any(len(group)>=100 for group in (tagged,*by_address)):
        raise Stop("同身份或同地址记录过多，需核对归属后再规划。")
    known=set()
    uncertain=set()
    for item in [*tagged,*(item for group in by_address for item in group)]:
        name=item.get("name","")
        if not name.endswith("."+zone):
            continue
        head=name[:-(len(zone)+1)]
        prefix=next((p for p in DNS_ROLE_PREFIXES if head.startswith(p)),"")
        label=head[len(prefix):]
        if not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,24}",label):
            continue
        marker=dns_identity(item)
        if marker==identity:
            known.add(label)
        elif item.get("type") in ("A","AAAA") and ip_identity(item.get("content")) in requested:
            if not prefix or prefix=="sub-" or re.fullmatch(re.escape(region)+r"[0-9]{2}",label):
                uncertain.add(label)
    if clean and (known or uncertain):
        raise Stop("从零部署仍找到本机或同地址的历史记录。请先按单独批准的清单处理。")
    if len(known)==1 and not (uncertain-known):
        return next(iter(known)),False
    if known or uncertain:
        candidates=known|uncertain
        print("发现以下需确认归属的编号：", "、".join(sorted(candidates)))
        chosen=ask("选择一个已确认属于当前 VPS 的原编号；输入 new 安排新的独立编号")
        if chosen in candidates:
            return chosen,True
        if chosen!="new":
            raise Stop("服务器归属未确认，已停止本次 DNS 规划。")
    for number in range(1,100):
        label=f"{region}{number:02d}"
        if len(label)>25:
            break
        names=(f"{prefix}{label}.{zone}" for prefix in ("",*DNS_ROLE_PREFIXES))
        if not any(cloudflare(token,"GET",route+"?"+urllib.parse.urlencode({"name":name,"per_page":100})) for name in names):
            return label,False
    raise Stop("该地区编号没有可用候选。")


def smart_dns_records(state):
    task=state["wizard"]
    roles=["direct","subscription",*task["roles"]]
    for option,role in (("admin","panel"),("store_admin","store-admin"),("aggregate","aggregate")):
        if task.get(option):
            roles.append(role)
    return dns_plan(state,roles)


class SmartDNS:
    """One deployment's DNS plan and monotonic wait budget."""
    def __init__(self,state,token):
        self.zone=state["zone"]
        self.token=token
        self.auto=state["wizard"]["auto_dns"]
        self.legacy=state["wizard"].get("dns_legacy_ids")
        self.reclaim=state["wizard"].get("dns_reclaim_ids")
        self.records={}
        for record in smart_dns_records(state):
            self.records.setdefault(record["name"],[]).append(record)
        self.clock=time.monotonic
        self.sleep=time.sleep
        now=self.clock()
        self.deadline=now+2400
        self.limits={}
        self.wait_started={}
        self.initial_negative={}
        self.servers=None
        self.ns_until=0
        self.ready={}
        self.readback={}
        self.blocked={}
        self.retry={}
        self.pending=set()

    def prepare(self,state):
        if PROGRESS is not None and self.auto:
            PROGRESS.set("dns_create","running")
        if "cdn" in state["wizard"]["roles"]:
            name=ingress(state,"cdn")["host"]
            try:
                if self.auto:
                    dns_api_plan(self.zone,self.records[name],self.token,write=False,allow_missing=True,
                                 legacy_ids=self.legacy,reclaim_ids=self.reclaim)
                if self.auto and state["wizard"].get("cdn_rule_write"):
                    check_planned_cdn(state,self.token,configure=True)
                else:
                    check_planned_cdn(state,self.token)
            except (Stop,OSError) as exc:
                self.blocked[name]=str(exc)
                print("[CDN 前置条件]",name,exc)
                if PROGRESS is not None:
                    PROGRESS.set("cdn","pending",detail="权限或区域条件不足")
        if self.auto:
            total_groups=len(self.records)
            done_groups=0
            for name,records in self.records.items():
                if name in self.blocked:
                    continue
                try:
                    dns_api_plan(self.zone,records,self.token,write=True,legacy_ids=self.legacy,reclaim_ids=self.reclaim)
                    self.readback[name]=self.clock()+300
                    done_groups+=1
                    print_step_progress("Cloudflare DNS 记录创建",done_groups,total_groups,name)
                except CloudflareAuthorization as exc:
                    if PROGRESS is not None:
                        PROGRESS.set("dns_create","failed",detail="DNS 写权限不足")
                    raise Stop(f"{exc} 请核对目标区域 DNS Edit 后从菜单 01 续接。") from None
                except (Stop,OSError) as exc:
                    self.blocked[name]=str(exc)
                    print("[DNS 计划待处理]",name,exc)
            if PROGRESS is not None:
                PROGRESS.set("dns_create","done" if done_groups==total_groups else "pending",
                             percent=done_groups*100/total_groups,detail=f"{done_groups}/{total_groups}")

    def require(self,domain,matches,expected):
        records=self.records[domain]
        proxied=records[0]["proxied"]
        if (expected is None)!=proxied or (not proxied and expected!={r["content"] for r in records}):
            raise Stop(f"{domain} 的 DNS 检查条件与已确认部署计划冲突。")
        if domain in self.blocked:
            raise Stop(self.blocked[domain])
        now=self.clock()
        if domain in self.ready:
            expires,addresses=self.ready[domain]
            if expires>now and matches(addresses):
                return set(addresses)
            del self.ready[domain]
        if domain in self.retry:
            after,reason=self.retry[domain]
            if now<after:
                self.pending.add(domain)
                raise DeploymentDNSPending(reason)
        if self.auto and self.readback.pop(domain,0)<=now:
            dns_api_plan(self.zone,records,self.token,write=False,legacy_ids=self.legacy,reclaim_ids=self.reclaim)
        negative=0
        try:
            addresses,ttl,negative,reason=self.probe(domain,matches,expected)
        except (OSError,ValueError,TypeError,KeyError,Stop) as exc:
            if isinstance(exc,PrerequisitePending):
                self.blocked[domain]=str(exc)
                raise Stop(str(exc)) from None
            addresses,ttl,reason=set(),0,"权威查询或网络异常："+str(exc)
        now=self.clock()
        if addresses:
            self.retry.pop(domain,None)
            self.limits.pop(domain,None)
            self.wait_started.pop(domain,None)
            self.initial_negative.pop(domain,None)
            self.ready[domain]=(now+max(0,min(300,ttl)),frozenset(addresses))
            if PROGRESS is not None:
                verified_cnt=len(self.ready)
                total_dns=len(self.records)
                if verified_cnt>=total_dns:
                    PROGRESS.set("dns_verify","done")
                else:
                    PROGRESS.set("dns_verify","running",percent=int(round(verified_cnt*100/total_dns)),
                                 detail=f"{verified_cnt}/{total_dns}")
            return addresses
        started_w=self.wait_started.setdefault(domain,now)
        limit=self.limits.setdefault(domain,min(self.deadline,now+300))
        if negative:
            limit=self.limits[domain]=min(self.deadline,max(limit,now+negative+60))
            self.initial_negative.setdefault(domain,negative)
        if now>=limit:
            if PROGRESS is not None:
                PROGRESS.set("dns_verify","failed",detail=f"{domain} 等待超时")
                PROGRESS.render(wait={"budget_pct":100,"timed_out":True,"domain":domain,
                                      "task":"DNS 等待超时，尚未通过验证","elapsed":now-started_w,"remaining":0},
                                running_note=False)
            raise Stop(f"{domain} 已达到 DNS 等待上限。{reason} 核对后从菜单 01 续接。")
        after=min(limit,now+max(30,min(60,negative//6)))
        message=f"{domain} {reason} 剩余 {int(limit-now)} 秒，下次约 {int(after-now)} 秒后复查。"
        self.retry[domain]=(after,message)
        self.pending.add(domain)
        elapsed_w=now-started_w
        budget_total=max(1.0,limit-started_w)
        budget_pct=min(99,int(round(elapsed_w*100/budget_total)))
        wait_payload={"budget_pct":budget_pct,"domain":domain,
                      "task":"等待公共递归否定缓存过期（SOA TTL）" if negative else "等待权威与公共 DNS 传播",
                      "elapsed":elapsed_w,"remaining":max(0,limit-now),"next_check":max(0,after-now)}
        if negative and self.initial_negative.get(domain,0)>0:
            init_neg=self.initial_negative[domain]
            neg_pct=max(0,min(99,int(round((init_neg-min(init_neg,negative))*100/init_neg))))
            wait_payload["neg_pct"]=neg_pct
        if PROGRESS is not None:
            PROGRESS.set("dns_verify","waiting",percent=len(self.ready)*100/len(self.records),detail=domain)
            PROGRESS.render(wait=wait_payload)
        else:
            print("[DNS 等待]",message,flush=True)
        raise DeploymentDNSPending(message)

    def probe(self,domain,matches,expected):
        now=self.clock()
        if self.servers is None or now>=self.ns_until:
            self.servers=authority_servers(self.zone)
            self.ns_until=self.clock()+300
        authority_blocked=False
        authority=[]
        try:
            authority=[authoritative_dns(ips,domain) for ips in self.servers.values()]
        except AuthoritativePort53Blocked:
            authority_blocked=True
        for values,_,cname in authority:
            if (expected is not None and cname) or (values and not matches(values) and
                    (expected is None or not values.issubset(expected))):
                raise PrerequisitePending(f"{domain} 权威记录与计划冲突，须核对地址、CNAME 或代理状态。")
        settled=(not authority_blocked) and all(matches(values) for values,_,_ in authority)
        local=dns_addresses(domain)
        positive=[]
        negatives=[]
        details=[]
        for label,resolver in zip(("Cloudflare","Google"),PUBLIC_DNS_RESOLVERS):
            try:
                values,ttl,missing,nxdomain=public_dns_snapshot(resolver,domain)
            except (OSError,ValueError,TypeError,KeyError,Stop):
                details.append(label+" 查询失败")
                continue
            if not nxdomain and matches(values):
                positive.append((values,ttl))
                details.append(label+" 匹配")
            else:
                needed={ipaddress.ip_address(ip).version for ip in (expected or set())}
                seconds=max((ttl for family,ttl in missing.items() if nxdomain or not needed or family in needed),default=0)
                if seconds:
                    negatives.append(seconds)
                details.append(f"{label} "+("NXDOMAIN" if nxdomain else "地址未匹配")+
                               (f"（SOA 否定 TTL {seconds} 秒）" if seconds else ""))
        if (settled or authority_blocked) and len(positive)==len(PUBLIC_DNS_RESOLVERS):
            if authority_blocked:
                print(domain,"出站 53 端口受限，已由 Cloudflare 与 Google 两家加密 DoH 交叉核验匹配，"+
                      ("本机匹配。" if matches(local) else "本机暂未匹配。"),flush=True)
            else:
                print(domain,"权威与两家公共 DNS 匹配，"+("本机匹配。" if matches(local) else "本机暂未匹配。"),flush=True)
            return set.union(*(values for values,_ in positive)),min(
                [ttl for _,ttl,_ in authority]+[ttl for _,ttl in positive]),0,""
        prefix="出站 53 端口受限（改由公共 DoH 核验）" if authority_blocked else ("权威记录正确" if settled else "权威记录尚未全部就绪")
        reason=prefix+"；"+"；".join(details)
        reason+="；本机 "+("匹配。" if matches(local) else "未匹配。")
        return set(),0,max(negatives,default=0) if (settled or authority_blocked) else 0,reason

    def next_round(self):
        if not self.pending:
            return False
        now=self.clock()
        target_name=min(self.pending,key=lambda name: self.retry[name][0])
        after=self.retry[target_name][0]
        self.pending.clear()
        if after>now:
            if ansi_enabled() and self.sleep is time.sleep:
                while (rem:=after-self.clock())>0:
                    lim=self.limits.get(target_name,self.deadline)
                    st_w=self.wait_started.get(target_name,now)
                    el=self.clock()-st_w
                    bpct=min(99,int(round(el*100/max(1.0,lim-st_w))))
                    cols=shutil.get_terminal_size((80,24)).columns
                    rem_text=fmt_duration(max(0,lim-self.clock()))
                    next_sec=max(1,int(round(rem)))
                    if cols>=115:
                        line=(f"\r{c_text('[等待中]','yellow')} DNS {target_name} · 等待预算 {progress_bar(bpct,12,'yellow')} · "
                              f"已等待 {fmt_duration(el)} · 剩余 {rem_text} · 复查 {next_sec}秒\033[K")
                    else:
                        line=(f"\r{c_text('[等待中]','yellow')} DNS {target_name} {bpct}% "
                              f"剩余 {rem_text} 复查 {next_sec}s\033[K")
                    print(line,end="",flush=True)
                    self.sleep(min(1.0,rem))
                print("",flush=True)
            else:
                self.sleep(after-now)
        return True


def prepare_smart_dns(state,token):
    if state["wizard"]["auto_dns"] or state["wizard"].get("native_dns01"):
        token=token or cloudflare_token(state["zone"])
    session=SmartDNS(state,token)
    session.prepare(state)
    return session


def ensure_dns_tools():
    if not shutil.which("dig"):
        print("正在通过系统软件源安装权威 DNS 查询工具。",flush=True)
        operation(["apt-get","update"],live=True,timeout=300)
        operation(["apt-get","install","-y","--no-install-recommends","bind9-dnsutils"],live=True,timeout=240)


TS_TAG="v310.29"
TS_REPO="AFK-in-RL/tsubasa"
TS_UNIT=UNITS/"viazen-tsubasa.service"
TS_BIN=Path("/usr/local/bin/viazen-tsubasa")
TS_KEY=BASE/"tsubasa.env"


def tsubasa_prompt():
    print("[6] Tsubasa "+TS_TAG+" · 实验性 UDP 纠错，增加流量。限非商业用途或另获授权。")
    print("复用 Hysteria2，客户端需另运行同版 tsubasa-client，不能直接导入普通订阅。")
    if not confirm("符合授权条件，启用第六项"):
        return None
    return port(ask("独立 IPv4 UDP 端口",15300))


def tsubasa_asset(release):
    if not isinstance(release,dict) or release.get("tag_name")!=TS_TAG or release.get("draft"):
        raise Stop("Tsubasa 发行版本不匹配。")
    names={f"tsubasa-{v}-linux-amd64.tar.gz" for v in (TS_TAG,TS_TAG[1:])}
    matches=[a for a in release.get("assets",[]) if a.get("name") in names]
    if len(matches)!=1 or not re.fullmatch(r"sha256:[0-9a-f]{64}",matches[0].get("digest") or ""):
        raise Stop("未找到唯一的 Tsubasa Linux amd64 包及官方 SHA-256，停止安装。")
    url=f'https://github.com/{TS_REPO}/releases/download/{TS_TAG}/{matches[0]["name"]}'
    if matches[0].get("browser_download_url")!=url:
        raise Stop("Tsubasa 下载地址不匹配。")
    return url,matches[0]["digest"][7:]


def tsubasa_binary():
    api=f"https://api.github.com/repos/{TS_REPO}/releases/tags/{TS_TAG}"
    try:
        with urllib.request.build_opener(NoRedirect(),urllib.request.ProxyHandler({})).open(api,timeout=15) as response:
            url,digest=tsubasa_asset(json.loads(response.read(1024*1024)))
        archive=cached_release(url,digest,80*1024**2)
        with tarfile.open(archive,"r:gz") as bundle:
            entries=[m for m in bundle if Path(m.name).name=="tsubasa-server"]
            if len(entries)!=1 or not entries[0].isfile() or not 0<entries[0].size<=64*1024**2:
                raise Stop("Tsubasa 压缩包没有唯一有效的服务端。")
            data=bundle.extractfile(entries[0]).read()
            if not data.startswith(b"\x7fELF\x02\x01") or data[18:20]!=b"\x3e\x00":
                raise Stop("Tsubasa 服务端架构不符。")
            return data,digest
    except (OSError,ValueError,tarfile.TarError,http.client.HTTPException,EOFError) as exc:
        raise Stop("无法读取 Tsubasa 官方发行信息或安装包，检查 GitHub 访问和 API 限额。") from exc


def tsubasa_backends(state):
    if not ipv4_enabled(state) or state.get("staged"):
        raise Stop("第六项暂需 IPv4 主地址和已完成部署的 Hysteria2。")
    try:
        with contextlib.closing(sqlite3.connect((DB/"s-ui.db").as_uri()+"?mode=ro",uri=True)) as db:
            rows=db.execute("SELECT tag, options FROM inbounds WHERE enable=1 AND type='hysteria2'").fetchall()
    except sqlite3.Error as exc:
        raise Stop("无法只读核对 S-UI 入站。") from exc
    pid=output(["systemctl","show","-p","MainPID","--value",SUI_UNIT.name])
    if not pid.isdigit() or pid=="0":
        raise Stop("未确认 S-UI 主进程。")
    sockets=listeners()
    ports=[]
    for tag,raw in rows:
        item=state.get("access",{}).get(tag,{})
        p=item.get("port")
        config=json.loads(raw)
        if (item.get("role")=="direct" and item.get("transport")=="udp" and p
                and config.get("listen_port")==p and config.get("listen")==direct_listen(state)
                and state.get("plan",{}).get(tag)==p and ("udp",p) in sockets
                and all(f"pid={pid}," in detail for _,detail in sockets["udp",p])):
            ports.append(p)
    return sorted(set(ports))


def tsubasa_ready(state,p,backend):
    ts=state.get("tsubasa",{})
    if (ts.get("port")!=p or ts.get("backend")!=backend or ts.get("version")!=TS_TAG
            or not TS_KEY.is_file() or not TS_BIN.is_file() or not TS_UNIT.is_file()
            or not active(TS_UNIT.name) or backend not in tsubasa_backends(state)):
        return False
    pid=output(["systemctl","show","-p","MainPID","--value",TS_UNIT.name])
    return pid.isdigit() and pid!="0" and any(f"pid={pid}," in detail for _,detail in listeners().get(("udp",p),()))


def tsubasa_service(p,backend):
    return f"""[Unit]
Description=ViaZen Tsubasa UDP tunnel
After=network.target s-ui.service viazen-guard.service
PartOf=s-ui.service
Requires=s-ui.service viazen-guard.service
[Service]
DynamicUser=yes
EnvironmentFile={TS_KEY}
ExecStart={TS_BIN} -listen 0.0.0.0:{port(str(p))} -upstream 127.0.0.1:{port(str(backend))} -fec
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
ProtectHome=yes
ProtectSystem=strict
RestrictAddressFamilies=AF_INET AF_UNIX
CapabilityBoundingSet=
LimitCORE=0
[Install]
WantedBy=multi-user.target
"""


def tsubasa_cleanup():
    if TS_UNIT.exists():
        operation(["systemctl","disable","--now",TS_UNIT.name])
    for path in (TS_UNIT,TS_BIN,TS_KEY):
        path.unlink(missing_ok=True)
    operation(["systemctl","daemon-reload"])


def remove_tsubasa(state,updated):
    # Keep a recoverable copy until both the service and firewall changes commit.
    files={path:(path.read_bytes(),mode) for path,mode in
           ((TS_UNIT,0o644),(TS_BIN,0o755),(TS_KEY,0o600)) if path.is_file()}
    running=active(TS_UNIT.name)
    enabled=operation(["systemctl","is-enabled","--quiet",TS_UNIT.name],check=False).returncode==0
    try:
        tsubasa_cleanup()
        apply_port_change(state,updated)
    except BaseException:
        for path,(data,mode) in files.items():
            atomic(path,data,mode)
        operation(["systemctl","daemon-reload"])
        if enabled:
            operation(["systemctl","enable",TS_UNIT.name])
        if running:
            operation(["systemctl","start",TS_UNIT.name])
        raise


def install_tsubasa(state,p,backend):
    require_root()
    platform_check()
    if state.get("tsubasa") or any(x.exists() or x.is_symlink() for x in (TS_UNIT,TS_BIN,TS_KEY)):
        raise Stop("已有 Tsubasa 配置或同名文件，未覆盖。请从 13 核对。")
    if output(["systemctl","show","-p","LoadState","--value",TS_UNIT.name],check=False)!="not-found":
        raise Stop("系统中已有同名服务，停止安装。")
    if backend not in tsubasa_backends(state):
        raise Stop("未找到计划中的 Hysteria2 直连监听。")
    deny=firewall_protected(state,listeners()) | set(state.get("plan",{}).values())
    for rule in state.get("port_rules",{}).values():
        deny.update(rule.get("closed",[]))
        deny.update(rule.get("allowed",[]))
    if p in deny or p in used_ports():
        raise Stop("Tsubasa 端口已占用、受保护或已有规则。")
    unit=tsubasa_service(p,backend)
    data,digest=tsubasa_binary()
    ts={"port":p,"backend":backend,"version":TS_TAG,"archive_sha256":digest}
    updated={**state,"tsubasa":ts}
    try:
        atomic(TS_BIN,data,0o755)
        atomic(TS_KEY,"TSUBASA_PASSWORD="+secrets.token_hex(32)+"\n")
        atomic(TS_UNIT,unit,0o644)
        operation(["systemctl","daemon-reload"])
        operation(["systemctl","enable","--now",TS_UNIT.name])
        for _ in range(15):
            time.sleep(0.3)
            if tsubasa_ready(updated,p,backend):
                break
        else:
            raise Stop("Tsubasa 未通过本机 UDP 监听检查。")
        apply_port_change(state,updated)
    except BaseException:
        tsubasa_cleanup()
        raise
    print(f"Tsubasa 已监听 UDP {p}，请核对云防火墙，菜单 13 查看配对参数。客户端尚未验收。")


def tsubasa_menu(state):
    ts=state.get("tsubasa")
    if ts:
        print("Tsubasa",ts["version"],"IPv4 UDP",ts["port"],"→ Hysteria2",ts["backend"])
        try:
            ready=tsubasa_ready(state,ts["port"],ts["backend"])
        except (Stop,OSError,ValueError):
            ready=False
        print("本机监听通过，外部连接待验证。" if ready else "服务或后端异常，请核对 Hysteria2 端口并重新配对。")
    else:
        print("未安装 Tsubasa。")
    action=menu_choice("1 加装  2 私密配对  3 移除或取消计划  0 返回",(0,1,2,3),0)
    if action=="1" and not ts:
        if state.get("wizard",{}).get("tsubasa"):
            raise Stop("已有第六项计划，请从 01 续接或先取消计划。")
        choices=tsubasa_backends(state)
        if not choices:
            raise Stop("请先从 02 部署 Hysteria2 直连节点。")
        print("可用 Hysteria2 端口：",*choices)
        backend=int(menu_choice("选择 Hysteria2 后端端口",choices,choices[0]))
        if p:=tsubasa_prompt():
            install_tsubasa(state,p,backend)
    elif action=="2" and ts and ready:
        if not sys.stdout.isatty() or not confirm("仅在私密终端显示隧道密钥"):
            return
        print(TS_KEY.read_text().strip())
        print("在客户端设置上述环境变量，再运行同版本客户端：")
        print(f'tsubasa-client -listen 127.0.0.1:15301 -server {state["address"]}:{ts["port"]} -fec -paths 4')
        print(f'在同机复制原 Hysteria2 节点（UDP {ts["backend"]}），改为 127.0.0.1:15301，显式保留原 SNI、认证和证书校验。')
    elif action=="3" and (ts or state.get("wizard",{}).get("tsubasa")):
        if not confirm("取消第六项并删除独立服务及密钥，保留原 Hysteria2"):
            return
        updated=json.loads(json.dumps(state))
        task=updated.get("wizard",{})
        task.pop("tsubasa",None)
        task.get("reasons",{}).pop("tsubasa",None)
        if "tsubasa" in task.get("finished",[]):
            task["finished"].remove("tsubasa")
        if updated.pop("tsubasa",None):
            remove_tsubasa(state,updated)
        else:
            save(updated)
        print("第六项已移除。")
    elif action!="0":
        print("当前状态不适用该操作。")


def smart_reserved_ports(options):
    task=options["wizard"]
    planned=[entry["port"] for entry in options.get("ingress",{}).values()]
    if task.get("tsubasa"):
        planned.append(task["tsubasa"])
    for key in ("admin","store_admin","aggregate"):
        info=task.get(key)
        if info and info.get("port"):
            planned.append(info["port"])
    if task.get("substore"):
        planned.append(task["substore"])
    if task.get("aggregate"):
        planned.append(task["aggregate"]["bridge_port"])
    return planned


def check_smart_ports(options):
    task=options["wizard"]
    occupied=used_ports()
    reserved=smart_reserved_ports(options)
    layout=task.get("ports")
    if layout is None:
        taken=occupied | set(reserved)
        listeners=[p for p in range(2095,2196) if p not in taken][:2]
        if len(listeners)!=2:
            raise Stop("默认管理及订阅端口范围内不足两个空闲端口。")
        free=iter(p for p in range(24401,24591) if p not in taken)
        direct={key:[next(free,None) for _ in range(count)] for key,count in task["modes"]}
        if any(None in slots for slots in direct.values()):
            raise Stop("可用直连端口不足，请减少所选节点数量或使用高级自定义。")
        layout={"listeners":listeners,"direct":direct}
    all_ports=[*reserved,*layout["listeners"],*(p for slots in layout["direct"].values() for p in slots)]
    if len(all_ports)!=len(set(all_ports)) or occupied.intersection(all_ports):
        raise Stop("部署计划的端口重复或已被占用。保留原计划，请先解决冲突。")
    return layout


def smart_plan():
    supplied=ask("请输入主域名（无域名直接回车）")
    ip_mode=not supplied
    zone=host(supplied) if supplied else ""
    if zone:
        protect_domain(zone)
    auto_dns=bool(zone and ask("1 Cloudflare 自动 DNS；2 手工 DNS",1)=="1")
    label=ask("地区标识（例如 us）" if auto_dns else "服务器标识（例如 eu01）",
              "ip-"+secrets.token_hex(4) if ip_mode else None)
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,24}",label):
        raise Stop("服务器标识格式不正确。")
    network=plan_addresses(zone)
    address=network["address"]
    v6_only=":" in address
    ip_light=ip_mode and menu_choice("无域名证书：1 尝试可信公网 IP HTTPS；2 暂按轻量部署",(1,2),1)=="2"
    extensions={}
    tier,modes=smart_protocol_selection(ip_mode,ip_light,extensions if not v6_only else None)
    email=ask("Let's Encrypt 邮箱") if not ip_light else ""
    if not ip_light and not re.fullmatch(r"[^@\s]+@[^@\s]+\.[^@\s]+",email):
        raise Stop("请输入有效邮箱。")
    token=""
    identity=""
    confirmed_legacy=False
    dns_mode=ask("DNS 部署方式：1 自动识别或新分配；2 已另行清理，从零部署",1) if auto_dns else "1"
    if dns_mode not in ("1","2"):
        raise Stop("DNS 部署方式无效。")
    clean=dns_mode=="2"
    while auto_dns:
        token=cloudflare_token(zone)
        try:
            identity=server_identity(zone)
            label,confirmed_legacy=region_label(label,zone,token,**network,identity=identity,clean=clean)
            CF_SESSION_TOKENS[zone]=token
            break
        except Stop as exc:
            if isinstance(exc,CloudflareAuthorization):
                CF_SESSION_TOKENS.pop(zone,None)
            print(exc)
            if not confirm("保留参数，重试 Cloudflare 记录检查"):
                raise
    domain=address if ip_mode else f"{label}.{zone}"
    sub=address if ip_mode else f"sub-{label}.{zone}"
    target=choose_reality_target({"domain":domain,**network},allow_pending=True) if wants_reality(modes) else ""
    task={"modes":modes,
          "roles":[],"smart":True,"tier":tier,"reality_target":target,"email":email,"auto_dns":auto_dns}
    result={"domain":domain,"subscription_domain":sub,"zone":zone,**network,"label":label,"ingress":{},"wizard":task}
    task.update(extensions)
    if ip_light:
        result["ip_light"]=True
    if identity:
        result["server_identity"]=identity
    for name in (domain,sub):
        protect_domain(name)
    if zone:
        choice=ask("可选入口（每个入口各新增一个 VLESS WS）：0 仅直连；1 加 CDN；2 加 Named Tunnel；3 两者都加",0)
        task["roles"]={"0":[],"1":["cdn"],"2":["tunnel"],"3":["cdn","tunnel"]}.get(choice)
        if task["roles"] is None:
            raise Stop("可选入口编号无效。")
        if v6_only and "cdn" in task["roles"]:
            raise Stop("当前 CDN 严格回源需要 IPv4。仅 IPv6 可选直连或已有 Named Tunnel。")
        for role in task["roles"]:
            result["ingress"][role]=entry_options(result,role)
        if task["roles"] and not token:
            print("所选 CDN/Tunnel 的 DNS-01 需要限区域 Token，即使主记录由你手工维护。")
            token=cloudflare_token(zone)
            cf_route(zone,token)
        if "cdn" in task["roles"]:
            task["cdn_rule_write"]=auto_dns
            print("CDN 会校验 Full (strict) 和 WebSocket。自动 DNS 模式的总体确认也授权按需新增仅匹配该 CDN 主机名的严格规则。")
            print("核对需要 Zone Settings Read、Config Settings Read，新增规则需要此区域的 Config Settings Write。")
    if any(NAMES[code][1] in ("vless","trojan") for code,_ in modes) or task["roles"]:
        task["xray_subscription"]=ask("同时生成独立的 v2rayNG/v2rayN 兼容订阅？1 启用；0 不启用",1)=="1"
    taken=used_ports() | {entry["port"] for entry in result["ingress"].values()}
    admin_host=f"admin-{label}.{zone}" if zone else address
    task["admin"]=admin_choice(admin_host,taken)
    if v6_only and task["admin"] and task["admin"].get("kind")!="native":
        raise Stop("仅 IPv6 请选官方原生 HTTPS 后台或 SSH。")
    store_choice=ask("Sub-Store：0 暂不安装；1 只管理服务；2 自动发布本机正式 HTTPS 聚合",0)
    if store_choice not in ("0","1","2"):
        raise Stop("Sub-Store 选项无效。")
    if store_choice!="0":
        p=next((p for p in range(3301,3351) if p not in taken),None)
        if p is None:
            raise Stop("Sub-Store 没有可用的默认回环端口。")
        task["substore"]=p
        print("总体确认包含安装官方 Sub-Store 和必要的固定版 Node.js。")
        if task["admin"] and task["admin"].get("port"):
            taken.add(task["admin"]["port"])
        if plan:=store_admin_choice(taken|{p},pure_ipv6=v6_only):
            task["store_admin"]=plan
            identity=store_admin_host(result)
            print(f"Sub-Store HTTPS 计划 {url_host(identity)}:{plan['port']} · 来源 {plan['network'] or '按所选地址族，以独立密码验证'}")
            if zone and not auto_dns:
                targets=(address,) if plan["network"] else selected_addresses(result)
                print(f"请为 {identity} 手工准备灰云 DNS 记录：{'、'.join(targets)}。")
        if store_choice=="2":
            reserved=used_ports() | set(smart_reserved_ports(result))
            free=[n for n in (24496,24498,24497,*range(24499,24591)) if n not in reserved]
            if len(free)<2:
                raise Stop("缺少独立聚合端口和专用回环桥接端口。")
            publication,bridge=free[:2]
            aggregate_host=f"merge-{label}.{zone}" if zone else address
            task["aggregate"]={"host":aggregate_host,"port":publication,"bridge_port":bridge,
                               "collection":"viazen-"+label,**network,"email":email}
            print(f"正式聚合 HTTPS 计划 {aggregate_host}:{publication} · 仅使用本机原生订阅。")
            print("选择正式聚合也授权按需安装发行版 Nginx 和二维码编码器。")
            if zone and not auto_dns:
                print("请为",aggregate_host,"手工准备灰云记录", "、".join(selected_addresses(result)))
            print("\n多 VPS 联合聚合配置")
            print("0. 独立部署（仅本机聚合）")
            print("1. 创建联合聚合组")
            print("2. 加入已有联合聚合组")
            fed_choice=ask("请选择",0)
            if fed_choice not in ("0","1","2"):
                raise Stop("多 VPS 联合聚合选项无效。")
            if fed_choice=="1":
                gname=ask("联合聚合组名称","viazen-mesh").strip()[:48] or "viazen-mesh"
                task["federation"]={"mode":"create","group_name":gname}
                print(f"联合聚合计划：创建无永久主节点的联合聚合组 {gname}（自动维护稳定集合 viazen-all）。")
            elif fed_choice=="2":
                inv_token=getpass.getpass("粘贴已有成员生成的一次性邀请令牌（不回显）：").strip()
                inv_info=fed_parse_invite(inv_token)
                BASE.mkdir(mode=0o700,exist_ok=True)
                atomic(FED_INVITE_PENDING,inv_token,0o600)
                task["federation"]={"mode":"join","group_id":inv_info["group_id"],"endpoint":inv_info["endpoint"]}
                print(f"联合聚合计划：通过一次性授权加入已有联合组（{inv_info['endpoint']}），登记后将自动同步全部成员。")
    if auto_dns:
        check_cloudflare_token(zone,token,cdn="cdn" in task["roles"])
        if confirmed_legacy:
            planned_dns=smart_dns_records(result)
            try:
                task["dns_legacy_ids"]=dns_api_plan(zone,planned_dns,token,write=False,
                                                    allow_missing=True,confirm_legacy=True)
            except Stop:
                reclaim_out={}
                checked_ids=dns_api_plan(zone,planned_dns,token,write=False,
                                         allow_missing=True,confirm_legacy=True,
                                         allow_reclaim=True,reclaim_out=reclaim_out)
                if not reclaim_out:
                    raise
                print("检测到以下同地址历史记录带有旧系统主机标记（同 IP 重装系统常见）：", "、".join(sorted(reclaim_out)))
                if not confirm("确认以上同地址记录属于当前重装后的 VPS，并允许刷新其主机归属标记"):
                    raise Stop("未确认认领同地址历史记录，已停止本次 DNS 规划。") from None
                task["dns_legacy_ids"]=checked_ids
                task["dns_reclaim_ids"]=reclaim_out
    if "cdn" in task["roles"]:
        try:
            check_planned_cdn(result,token)
        except Stop as exc:
            print("[条件不足] CDN 保留待续接。",exc)
            print("确认后尝试安全补齐缺少的专用严格规则。若权限或区域条件仍不足，其他项目照常部署。")
        else:
            print("[已通过只读预检] CDN 的 Full (strict) 和 WebSocket。")
    task["native_dns01"]=bool(token and zone)
    print("目标系统",os_info().get("PRETTY_NAME",platform.system()).strip('"'),platform.machine())
    print(f"官方 S-UI {SUI_VERSION} · 内置 sing-box {CORE_VERSION}")
    print("智能部署计划",label)
    print("部署地址", "、".join(selected_addresses(result)))
    print("节点直连",domain,"· 原生远程订阅",sub)
    print("所选协议",len({NAMES[key][1] for key,_ in modes}),"种 · 直连组合",len(modes),"类 · 计划直连",
          sum(count for _,count in modes),"个 · 可选边缘节点",len(task["roles"]),"个")
    task["ports"]=check_smart_ports(result)
    if task.get("tsubasa"):
        print(f'[6] Tsubasa 独立入口 IPv4 UDP {task["tsubasa"]} → 本机 Hysteria2 UDP {task["ports"]["direct"]["hy2"][0]}，不写入订阅。')
    panel_port,sub_port=task["ports"]["listeners"]
    print(f"面板 TCP {panel_port}，原生 HTTPS 订阅 TCP {sub_port}。")
    for code,slots in task["ports"]["direct"].items():
        transport=NAMES[code][2]
        print_protocol(code,detail=f" {'TCP/UDP' if transport=='both' else transport.upper()} 端口 {','.join(map(str,slots))}")
    for role,entry in result["ingress"].items():
        print(ENTRY_NAMES[role],entry["host"],"TCP",entry["port"])
        print_protocol("ws",role=role)
    if task.get("xray_subscription"):
        print("另生成原生 v2rayNG/v2rayN 兼容 HTTPS 订阅。")
    print("证书","轻量阶段暂不申请" if ip_light else "Cloudflare DNS-01" if task["native_dns01"] else "Let's Encrypt HTTP-01")
    if ip_mode and not ip_light:
        print("公网 IP 使用短期证书。")
    if task.get("substore") and not task.get("aggregate"):
        print("选择了 Sub-Store 服务。正式聚合下载需另选集合及发布入口，安装服务后仍待交付。")
    configure_node_names(result,modes,task["roles"])
    for code,count in modes:
        print("客户端名称", "、".join(node_tags(result,code,number)[0] for number in range(1,count+1)))
    if zone and not auto_dns:
        print("手动 DNS 请核对该编号在其他 VPS 上尚未使用。")
    print("计划启用 BBR + fq 和 SSH Fail2ban；默认拒绝策略需第二个 SSH 会话确认。")
    if not confirm("执行以上轻量部署计划" if ip_light else "同意 Let's Encrypt 服务条款并执行以上部署计划"):
        raise Stop("已取消智能部署。")
    atomic(WIZARD_PLAN,json.dumps(result))
    return result,token


def wants_reality(modes):
    return any(code in ("reality","reality-grpc") for code,_ in modes)


def deploy_selected(modes,panel,*,upgrade_ip=False,dns_token="",automatic=True):
    saved=False
    def backup_once():
        nonlocal saved
        if not saved:
            official_backup()
            saved=True

    initial=current()
    total_nodes=sum(count for _,count in modes)
    order=sorted(modes,key=lambda pair: pair[0] not in IP_LIGHT) if (
        initial.get("wizard",{}).get("smart") and not initial.get("zone") and not initial.get("public")
    ) else modes
    for code,count in order:
        state=current()
        if not any(missing_plan(state,[(code,count)])):
            continue
        task=state.get("wizard",{})
        if task.get("smart") and wants_reality([(code,count)]) and not task.get("reality_target"):
            print("[待处理]",NAMES[code][0],"需要获授权且通过检查的 Reality 目标。")
            continue
        if task.get("smart") and state.get("ip_light") and not upgrade_ip and code not in IP_LIGHT:
            print("[待处理]",NAMES[code][0],"需要可信 IP 证书。")
            continue
        try:
            batch([(code,count)],panel=panel,show=False,upgrade_ip=upgrade_ip,automatic=automatic,dns_token=dns_token,backup=backup_once)
            after_n=current()
            done_n=total_nodes-len(list(missing_plan(after_n,modes)))
            if PROGRESS is not None:
                PROGRESS.set_nodes(done_n,total_nodes)
            print_step_progress("直连节点部署",done_n,total_nodes,NAMES[code][0],done=done_n>=total_nodes)
        except (Stop,OSError,ValueError) as exc:
            print("[待处理]",NAMES[code][0],str(exc) if isinstance(exc,Stop) else "本机服务或连接失败。")
            if isinstance(exc,PrerequisitePending) or current().get("staged"):
                break
    state=current()
    if upgrade_ip and not state.get("public") and not state.get("staged") and not any(missing_plan(state,modes)):
        batch(modes,panel=panel,show=False,upgrade_ip=True,automatic=automatic,dns_token=dns_token,backup=backup_once)


def wizard():
    global PROGRESS
    fresh=not STATE.exists()
    try:
        deploy_wizard()
        if fresh and STATE.exists() and sys.stdin.isatty() and sys.stdout.isatty():
            state=current()
            if state.get("public") and not state.get("wizard") and not state.get("staged"):
                choice=menu_choice("可选独立浏览器代理：1 自动 HTTPS 与专用 DNS；2 手工配置；0 跳过（不影响订阅）",range(3),0)
                if choice=="1":bp_install("https",dns_choice="1")
                elif choice=="2":browser_proxy_menu(dns_choice="2")
            else:print("核心部署仍有待处理项，之后主菜单 14 可单独配置独立浏览器代理。")
    finally:
        PROGRESS=None

def deploy_wizard():
    global PROGRESS
    dns_token=""
    session=None
    if STATE.exists():
        state=current()
        verify_ipv6_plan(state)
        if not state.get("wizard"):
            raise Stop("现有环境用维护菜单新增。向导仅初装或续接已开始的向导。")
        if state.get("server_identity") and state["server_identity"]!=server_identity(state["zone"]):
            raise Stop("服务器身份已变化。保留现有服务，请核对原部署计划后再续接。")
        task=state["wizard"]
        if task.get("smart"):
            PROGRESS=DeployProgress(state)
            if active("s-ui.service") and active("viazen-guard.service"):
                PROGRESS.set("base_install","done",detail="沿用已核验的基础服务")
        print("[检查已有部署] 保留已建立节点、认证及订阅。")
        if active("s-ui.service"):
            print("[已完成] S-UI 已安装且正在运行，跳过重复安装。")
        if state.get("certificate_source"):
            print("[已登记] 已有证书；需要时先校验证书，再决定是否续接。")
        if task.get("smart") and not state.get("staged") and (pending:=list(missing_plan(state,task["modes"]))):
            print("待完成节点","、".join(pending))
            change=ask("回车继续；输入待取消的单个协议代号", "")
            if change:
                count=dict(task["modes"]).get(change)
                if not count or len(list(missing_plan(state,[(change,count)])))!=count or len(task["modes"])==1:
                    raise Stop("只可取消尚未开始的协议。至少保留一个已选协议。")
                if confirm("从本次计划取消 "+NAMES[change][0]):
                    if change=="hy2":
                        task.pop("tsubasa",None)
                    state["cancelled_protocols"]=[*state.get("cancelled_protocols",[]),[change,count]]
                    task["modes"]=[pair for pair in task["modes"] if pair[0]!=change]
                    save(state)
            if wants_reality(task["modes"]) and any(missing_plan(state,[(k,n) for k,n in task["modes"] if wants_reality([(k,n)])])):
                task["reality_target"]=choose_reality_target(state,task.get("reality_target"),allow_pending=True)
                save(state)
        pending_roles=[role for role in task.get("roles",[])
                       if not any(item.get("role")==role for item in state.get("access",{}).values())]
        if task.get("smart") and not state.get("staged") and pending_roles:
            print("待完成可选边缘入口", "、".join(f"{role}（{ENTRY_NAMES[role]}）" for role in pending_roles))
            drop_role=ask("回车继续；输入要放弃的可选入口代号（如 cdn 或 tunnel）", "").strip().lower()
            if drop_role:
                if drop_role not in pending_roles:
                    raise Stop("只可放弃尚未部署的可选边缘入口（" + "/".join(pending_roles) + "）。")
                if confirm(f"从本次部署计划放弃尚未部署的 {ENTRY_NAMES[drop_role]}（以后仍可从菜单 06 单独新增）"):
                    task["roles"]=[r for r in task["roles"] if r!=drop_role]
                    if drop_role=="cdn":
                        task.pop("cdn_rule_write",None)
                    reasons=dict(task.get("reasons") or {})
                    reasons.pop(drop_role,None)
                    task["reasons"]=reasons
                    (state.get("ingress") or {}).pop(drop_role,None)
                    save(state)
                    if PROGRESS is not None:
                        PROGRESS=DeployProgress(state)
                        if active("s-ui.service") and active("viazen-guard.service"):
                            PROGRESS.set("base_install","done",detail="沿用已核验的基础服务")
                    expected_now=set(task["roles"])|{"bbr","fail2ban","firewall"}
                    if task.get("xray_subscription"): expected_now.add("xray")
                    if task.get("admin"): expected_now.add("admin")
                    if task.get("substore"): expected_now.add("substore")
                    if task.get("store_admin"): expected_now.add("store-admin")
                    if task.get("aggregate"): expected_now|={"aggregate","aggregate-qr"}
                    if task.get("federation"): expected_now.add("federation")
                    done_now=set(task.get("finished") or ())
                    if state.get("strict_firewall"):
                        done_now.add("firewall")
                    if not list(missing_plan(state,task["modes"])) and expected_now.issubset(done_now) and not state.get("staged"):
                        state.pop("wizard",None)
                        save(state)
                        print(f"已放弃可选边缘入口 {drop_role}；其余全部部署项已就绪，部署状态已更新为完成。")
                        overview(state,ssh_instructions=False)
                        return
    elif WIZARD_PLAN.exists() or ask("1 智能一键部署；2 完整或高级自定义",1)=="1":
        platform_check()
        require_fresh_install()
        firewall_conflict()
        if WIZARD_PLAN.exists():
            state=json.loads(WIZARD_PLAN.read_text())
            print("[续接中] 使用原安装计划与服务器标识，只处理未完成步骤。")
        else:
            state,dns_token=smart_plan()
        verify_ipv6_plan(state)
        task=state["wizard"]
        task["ports"]=check_smart_ports(state)
        PROGRESS=DeployProgress(state)
        PROGRESS.render()
        if state["zone"]:
            if state.get("server_identity") and state["server_identity"]!=server_identity(state["zone"]):
                raise Stop("服务器身份已变化，未执行保存的 DNS 计划。")
            session=prepare_smart_dns(state,dns_token)
        state=install(state)
        PROGRESS.set("base_install","done")
        WIZARD_PLAN.unlink(missing_ok=True)
    else:
        mem,disk=platform_check()
        firewall_conflict()
        require_fresh_install()
        print(f"环境通过预检，内存 {mem} MiB，可用磁盘 {disk} MiB。")
        selection=ask("1 灰云直连；2 加 CDN；3 加 Named Tunnel；4 两者都加（每个可选节点入口各新增一个 VLESS WS）；5 无域名公网 IP 完整模式；6 独立橙云订阅；7 无域名轻量（无需证书）",1)
        roles={"1":[],"2":["cdn"],"3":["tunnel"],"4":["cdn","tunnel"],"5":[],"6":[],"7":[]}.get(selection)
        if roles is None:
            raise Stop("未知入口组合。")
        ip_mode=selection in ("5","7")
        modes=edit_modes([("reality",1),("ss2022",1)],True,allowed=("reality","ss2022")) if selection=="7" else mode_selection(ip_mode)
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
        configure_node_names(state,modes,roles)
        if not ip_mode:
            dns_roles=["direct","subscription",*roles]
            if "cdn" in roles:
                try:
                    dns_token=cloudflare_token(zone)
                    check_planned_cdn(state,dns_token)
                    CF_SESSION_TOKENS[zone]=dns_token
                except Stop as exc:
                    dns_token=""
                    dns_roles.remove("cdn")
                    print("[条件不足]",exc,"直连可继续，补齐条件后请用 06 续接 CDN。")
            dns_token=dns_workflow(state,dns_roles) or dns_token
        state=install(state)
    if state["phase"]=="安装准备":
        raise Stop("初装准备阶段中断。请先核对服务和现场备份。")
    task=state["wizard"]
    if task.get("smart") and state.get("zone"):
        smart_domain_deployment(state,session or prepare_smart_dns(state,dns_token))
        return
    upgrade_ip=task.get("upgrade_ip",False)
    light_modes=[pair for pair in task["modes"] if pair[0] in IP_LIGHT]
    if state.get("ip_light") and state.get("plan") and not upgrade_ip and not state.get("staged") and not any(missing_plan(state,light_modes)):
        if not confirm("从轻量模式升级到可信 IP HTTPS，保留现有节点"):
            overview(state)
            return
        if not any(key not in IP_LIGHT for key,_ in task["modes"]):
            task["modes"]=mode_selection(True)
        task["upgrade_ip"]=upgrade_ip=True
        save(state)
    if not state.get("public"):
        for name in sorted({state["domain"],sub_host(state)}):
            if ip_identity(name) or (name==sub_host(state) and state.get("subscription_front")=="cdn"):
                continue
            verify_direct_dns(name,selected_addresses(state),wait=True)
    need_direct=not state.get("public") or any(missing_plan(state,task["modes"]))
    missing_edges=any(not any(item["role"]==role for item in state.get("access",{}).values()) for role in task["roles"])
    panel=Panel(state,use_initial=True) if need_direct or missing_edges and not task.get("smart") else None
    if need_direct:
        if task.get("smart") and not state.get("certificate_source") and not dns_token:
            if task.get("auto_dns"):
                dns_token=apply_dns_retry(state["zone"],dns_plan(state,["direct","subscription"]),
                                          legacy_ids=task.get("dns_legacy_ids"),
                                          reclaim_ids=task.get("dns_reclaim_ids"))
            elif task.get("native_dns01"):
                dns_token=cloudflare_token(state["zone"])
        deploy_selected(task["modes"],panel,upgrade_ip=upgrade_ip,dns_token=dns_token,automatic=task.get("smart",False))
    if not current().get("public"):
        state=current()
        overview(state)
        if state.get("ip_light") and not state.get("staged") and not any(missing_plan(state,task["modes"])):
            print("所选轻量节点已登记。菜单 01 可选升级到可信 HTTPS。")
            show_links(state)
        else:
            print("向导保留未完成步骤，请从菜单 01 续接。")
        return
    if task.get("smart"):
        smart_followup(panel,dns_token)
        return
    unfinished_roles=[]
    for role in task["roles"]:
        if any(item["role"]==role for item in current().get("access",{}).values()):
            continue
        try:
            batch(role=role,panel=panel,show=False,dns_token=dns_token)
        except (Stop,OSError,ValueError) as exc:
            unfinished_roles.append(role)
            print(ENTRY_NAMES[role],"未就绪：",str(exc) if isinstance(exc,Stop) else "连接或配置检查失败。")
            print("直连订阅保持可用。排除问题后可从菜单 01 继续。")
    state=current()
    missing=list(missing_plan(state,task["modes"]))
    total=sum(count for _,count in task["modes"])
    print("本机已登记节点",total-len(missing),"/",total)
    if missing:
        print("待完成节点","、".join(missing))
    if state.get("public") and not state.get("staged") and not missing and not unfinished_roles:
        state.pop("wizard",None)
        save(state)
    overview(state,ssh_instructions=not task.get("smart"))
    show_links(state)


def smart_domain_deployment(state,session):
    global SMART_DNS
    ensure_dns_tools()
    SMART_DNS=session
    PROGRESS.render()
    attempted=set()
    try:
        while True:
            state=current()
            needed=not state.get("public") or any(missing_plan(state,state["wizard"]["modes"]))
            if needed and not state.get("staged") and "direct" not in attempted:
                try:
                    PROGRESS.set("direct_nodes","running")
                    for name in dict.fromkeys((sub_host(state),state["domain"])):
                        if not session.records[name][0]["proxied"]:
                            verify_direct_dns(name,selected_addresses(state))
                    deploy_selected(state["wizard"]["modes"],Panel(state,use_initial=True),
                                    dns_token=session.token,automatic=True)
                    if not session.pending:
                        attempted.add("direct")
                except DeploymentDNSPending:
                    pass
                except (Stop,OSError,ValueError) as exc:
                    attempted.add("direct")
                    PROGRESS.set("direct_nodes","pending",detail=str(exc) if isinstance(exc,Stop) else "本机服务异常")
                    print("[待续接] 直连节点",exc)
            smart_followup(None,session.token,session=session,attempted=attempted)
            if not session.next_round():
                return
    finally:
        SMART_DNS=None


def smart_trial_health(state,ssh_ports=()):
    if not active("s-ui.service") or not active("viazen-guard.service"):
        raise Stop("S-UI 或基础防护未正常运行。")
    live=listeners()
    required={("tcp",p) for p in ssh_ports}
    if state.get("public"):
        required.add(("tcp",state["sub_port"]))
    for node in state.get("access",{}).values():
        required.update((kind,node["port"]) for kind in ("tcp","udp")
                        if node["transport"] in (kind,"both"))
    if required-live.keys():
        raise Stop("已选节点、订阅或 SSH 的必要监听未齐全。")
    tasks=state.get("wizard",{})
    names=[state["client_name"]] if state.get("public") else []
    if state.get("public") and (state.get("xray_verified") or tasks.get("xray_subscription")):
        if not state.get("xray_verified") or not state.get("xray_client"):
            raise Stop("兼容订阅还需同步，请在菜单 03 → 7 检查。")
        names.append(state["xray_client"])
    for name in names:
        nodes,_=check_uri_body(subscription(state,name))
        if not nodes:
            raise Stop("官方订阅未返回可核验节点。")
        if ipv6_enabled(state):
            check_uri_body(subscription(state,name,connect_address=state.get("address6") or state["address"]))
    if plan:=tasks.get("aggregate"):
        publication=published_aggregate(plan)
        if not publication:
            raise Stop("正式聚合服务未就绪。")
        check_direct_subscription(aggregate_url(publication,plan["collection"],"uri"),selected_addresses(plan))
    elif SUBSTATE.is_file():
        publication=json.loads(SUBSTATE.read_text()).get("publication",{})
        names=[name for name,item in publication.get("collections",{}).items() if item.get("enabled")]
        if names and not active("viazen-aggregate.service"):
            raise Stop("已有正式聚合服务未运行。")
        if names:
            target=aggregate_url(publication,names[0],"uri")
            if publication.get("origin_nets"):
                check_public_subscription(target,dns_addresses(publication["domain"]))
            else:
                addresses=tuple(publication.get("origin_addresses") or (publication.get("origin_address") or state["address"],))
                check_direct_subscription(target,addresses)


def smart_followup(panel,dns_token,*,session=None,attempted=None):
    state=current()
    task=state["wizard"]
    missing=list(missing_plan(state,task["modes"]))
    if state.get("staged") or (session is None and missing and
            not any(item["role"]=="direct" for item in state.get("access",{}).values())):
        overview(state,ssh_instructions=False)
        if missing:
            print("待完成直连节点","、".join(missing))
        print("基础部署待续接，已开放的原生订阅保留。选定增强功能随后执行。")
        return
    finished=task.get("finished",[])
    if attempted is None:
        attempted=set()
    # Each checkpoint is saved only after its service or rules have been checked.
    def step(key,action,verified):
        if session is not None and key in attempted:
            return
        fail_reason=""
        try:
            already_ready=bool(verified())
            if key in finished and already_ready:
                attempted.add(key)
                if PROGRESS is not None:
                    PROGRESS.set(key,"done")
                print("[已完成]",key,"· 保留现有配置")
                return
            if key in finished:
                finished.remove(key)
            if PROGRESS is not None:
                PROGRESS.set(key,"running")
            if not already_ready:
                print("[执行中]",key)
                action()
            if not verified():
                raise Stop("尚未确认生效。")
        except DeploymentDNSPending:
            if key in finished:
                finished.remove(key)
            if PROGRESS is not None:
                PROGRESS.set(key,"waiting")
        except (Stop,OSError,ValueError,KeyError) as exc:
            attempted.add(key)
            if key in finished:
                finished.remove(key)
            fail_reason=str(exc) if isinstance(exc,Stop) else "检查外部条件与服务状态。"
            if PROGRESS is not None:
                short_reason=("权限不足" if isinstance(exc,CloudflareAuthorization) or "403" in fail_reason
                              else "条件待处理" if isinstance(exc,PrerequisitePending) else "待续接")
                PROGRESS.set(key,"pending",detail=short_reason)
            print("[待续接]",key,fail_reason)
            if key=="admin":
                print("所选 HTTPS 后台仍待从菜单 01 续接。菜单 04 的 SSH 隧道仅供应急。")
            if key=="store-admin":
                print("Sub-Store HTTPS 后台尚未就绪，可从菜单 05 → 6 查看 SSH 备用方式。")
        else:
            attempted.add(key)
            finished.append(key)
            if PROGRESS is not None:
                PROGRESS.set(key,"done")
            print("[已完成]",key)
        updated=current()
        if "wizard" in updated:
            updated["wizard"]["finished"]=finished
            reasons=dict(updated["wizard"].get("reasons") or {})
            if fail_reason:
                reasons[key]=fail_reason[:240]
            else:
                reasons.pop(key,None)
            updated["wizard"]["reasons"]=reasons
            save(updated)

    def dns_for(role):
        nonlocal dns_token
        if session is not None:
            for record in dns_plan(current(),[role]):
                if record["name"] in session.blocked:
                    raise Stop(session.blocked[record["name"]])
            return
        if task["auto_dns"]:
            dns_token=apply_dns_retry(state["zone"],dns_plan(current(),[role]),dns_token,
                                      legacy_ids=task.get("dns_legacy_ids"),
                                      reclaim_ids=task.get("dns_reclaim_ids"))
        elif role in ("cdn","tunnel"):
            dns_token=dns_token or cloudflare_token(state["zone"])

    def add_edge(role):
        nonlocal dns_token
        dns_for(role)
        if role=="cdn":
            edge_token=dns_token or cloudflare_token(state["zone"])
            try:
                check_planned_cdn(current(),edge_token)
            except CloudflareAuthorization:
                dns_token=""
                CF_SESSION_TOKENS.pop(state["zone"],None)
                raise
        batch(role=role,panel=panel,show=False,automatic=True,dns_token=dns_token)
        if not current().get("xray_verified"):
            attempted.discard("xray")

    def add_admin():
        if state["zone"]:
            dns_for("panel")
        if task["admin"].get("kind")=="native":
            native_dashboard(current(),task["admin"],dns_token=dns_token,automatic=True)
        else:
            remote_panel(current(),plan=task["admin"],dns_token=dns_token)

    def add_xray():
        xstate=current()
        count,_=xray_subscription(xstate,panel or Panel(xstate,use_initial=True))
        print(f"独立 v2rayNG/v2rayN 订阅已核对 {count} 个入站，客户端导入待验证。")

    expected={"bbr","fail2ban","firewall",*task["roles"]}
    if task.get("tsubasa"):
        expected.add("tsubasa")
        backend=task["ports"]["direct"]["hy2"][0]
        if not missing and not state.get("staged"):
            step("tsubasa",lambda: install_tsubasa(current(),task["tsubasa"],backend),
                 lambda: tsubasa_ready(current(),task["tsubasa"],backend))
    wants_xray=task.get("xray_subscription")
    direct_xray=wants_xray and any(NAMES[code][1] in ("vless","trojan") and
        len(list(missing_plan(state,[(code,count)])))<count for code,count in task["modes"])
    if wants_xray:
        expected.add("xray")
    if session is None or state.get("public"):
        if direct_xray:
            step("xray",add_xray,lambda: bool(current().get("xray_verified")))
        for role in task["roles"]:
            step(role,lambda: add_edge(role),lambda: any(x["role"]==role for x in current().get("access",{}).values()))
        if wants_xray and (not direct_xray or task["roles"] and not current().get("xray_verified")):
            step("xray",add_xray,lambda: bool(current().get("xray_verified")))
    if task.get("admin"):
        expected.add("admin")
        def admin_ready():
            latest=current()
            plan=task["admin"]
            if plan.get("kind")=="native":
                if latest.get("native_admin",{}).get("host")!=plan["host"] or latest.get("admin_locked"):
                    return False
                check_native_dashboard(latest)
                return True
            return bool(latest.get("remote_panel")) and active("viazen-remote-panel.service")

        step("admin",add_admin,admin_ready)
    if task.get("substore"):
        expected.add("substore")
        step("substore",lambda: substore_install(planned_port=task["substore"]),
             lambda: SUBSTATE.exists() and active("viazen-substore.service"))
    if task.get("store_admin"):
        def add_store_admin():
            if not SUBSTATE.exists() or not active("viazen-substore.service"):
                raise Stop("请先完成 Sub-Store 安装。")
            sub=json.loads(SUBSTATE.read_text())
            if state["zone"]:
                if store_admin_host(current())==sub.get("publication",{}).get("domain"):
                    raise Stop("Sub-Store 管理域名与现有订阅冲突。")
                dns_for("store-admin")
            substore_admin(current(),sub,plan=task["store_admin"],
                           dns_token=dns_token if task["auto_dns"] else "")
        expected.add("store-admin")
        step("store-admin",add_store_admin,
             lambda: bool(current().get("store_admin")) and active(STORE_ADMIN_SERVICE))
    if plan:=task.get("aggregate"):
        def add_aggregate():
            nonlocal dns_token
            if not SUBSTATE.exists() or not active("viazen-substore.service"):
                raise Stop("请先完成本机 Sub-Store 安装。")
            if state["zone"]:
                dns_for("aggregate")
                if task.get("native_dns01"):
                    dns_token=dns_token or cloudflare_token(state["zone"])
            automatic_aggregate(current(),plan,dns_token)

        expected.update(("aggregate","aggregate-qr"))
        if session is None or state.get("public"):
            step("aggregate",add_aggregate,lambda: bool(published_aggregate(plan)))
        publication=published_aggregate(plan)
        if publication and (session is None or "aggregate-qr" not in attempted):
            try:
                check_direct_subscription(aggregate_url(publication,plan["collection"],"uri"),selected_addresses(plan))
            except (Stop,OSError):
                print("正式聚合复核未通过。保留原生订阅，暂不显示聚合二维码。")
                if "aggregate" in finished:
                    finished.remove("aggregate")
                    updated=current()
                    updated["wizard"]["finished"]=finished
                    save(updated)
            else:
                step("aggregate-qr",aggregate_qr_tools,lambda: bool(shutil.which("qrencode")))
                if session is None and confirm("在当前可信终端显示正式聚合地址与二维码"):
                    show_aggregate(publication,plan["collection"])
    if fed_plan:=task.get("federation"):
        def add_federation():
            if not SUBSTATE.exists() or not published_aggregate(task["aggregate"]):
                raise Stop("请先完成本机正式 HTTPS 聚合发布。")
            if FEDSTATE.is_file():
                existing = fed_load()
                if existing["self_id"] not in existing["members"]:
                    raise Stop("本机联合身份已撤销，需重新授权。")
                ensure_federation_service(existing)
                fed_sync_now(force_reconcile=True)
                return
            if fed_plan.get("mode")=="create":
                fed_st=fed_create_group(fed_plan.get("group_name") or "viazen-mesh")
                print(f"已创建联合聚合组 {fed_st['group_name']}（Group ID：{fed_st['group_id']}）。")
                print("后续可从菜单 05 → 14 → 2 生成一次性邀请令牌供新 VPS 加入。")
            elif fed_plan.get("mode")=="join":
                inv_tok=""
                if FED_INVITE_PENDING.is_file():
                    candidate=FED_INVITE_PENDING.read_text().strip()
                    try:
                        fed_parse_invite(candidate)
                        inv_tok=candidate
                    except Stop as exc:
                        FED_INVITE_PENDING.unlink(missing_ok=True)
                        print(f"原一次性邀请令牌已失效（{exc}）。")
                if not inv_tok:
                    inv_tok=getpass.getpass("请在已有成员（菜单 05 → 14 → 2）生成并粘贴新邀请令牌（不回显，留空跳过待续接）：").strip()
                    if not inv_tok:
                        raise Stop("暂未提供新的联合邀请令牌，可稍后从菜单 01 或 05 → 14 继续。")
                try:
                    fed_st=fed_join_group(inv_tok)
                finally:
                    FED_INVITE_PENDING.unlink(missing_ok=True)
                print(f"已加入联合聚合组 {fed_st['group_name']}，当前成员：{', '.join(fed_member_slugs(fed_st).values())}。")
            else:
                raise Stop("未知联合聚合计划模式。")

        expected.add("federation")
        if session is None or published_aggregate(task.get("aggregate") or {}):
            def federation_ready():
                if not FEDSTATE.is_file() or not SUBSTATE.is_file() or not active(FED_SERVICE):
                    return False
                local = fed_load()
                store = json.loads(SUBSTATE.read_text())
                published = (store.get("publication") or {}).get("collections", {})
                return (local["self_id"] in local["members"] and not store.get("fed_publish_pending")
                        and published.get("viazen-all", {}).get("enabled") is True)
            step("federation",add_federation,federation_ready)
    step("bbr",lambda: bbr(automatic=True),bbr_ready)
    step("fail2ban",lambda: ssh_protection(automatic=True),
         lambda: bool(shutil.which("fail2ban-client")) and operation(["fail2ban-client","status","sshd"],check=False).returncode==0)
    if session is not None and session.pending:
        return
    def enable_strict():
        review=current()
        smart_trial_health(review)
        print("请先从实际客户端验证普通订阅刷新、代表性业务及已选增强，再尝试严格防护。")
        print("尚未验收时可先返回主菜单，从 12 查看私密交付。")
        if not confirm("实际客户端已通过必要验收，且可打开第二条 SSH 会话"):
            raise Stop("保留基础防护及部署结果，实机验证后从菜单 01 续接。")
        strict_guard(review,verify=smart_trial_health)

    pending=(expected-{"firewall"})-set(finished)
    core_pending=pending-{"cdn","tunnel","tsubasa"}
    edge_pending=pending&{"cdn","tunnel"}
    if not core_pending and not any(missing_plan(current(),task["modes"])) and not current().get("staged"):
        if edge_pending:
            print("可选边缘入口（"+ "、".join(sorted(edge_pending))+"）尚待处理，其余直连节点与核心后台已就绪。")
            print("可现在开启严格防护第二 SSH 确认；后续补齐条件从菜单 01 续接边缘入口时会自动放行新端口。")
        step("firewall",enable_strict,lambda: bool(current().get("strict_firewall")))
    else:
        print("严格防护尚未开始试用，基础防护继续生效。请先完成下列核心节点和附加任务，再开启第二 SSH 确认。")
    state=current()
    missing=list(missing_plan(state,task["modes"]))
    if not missing and expected.issubset(finished) and not state.get("staged"):
        state.pop("wizard")
        save(state)
        if PROGRESS is not None and session is not None and not session.blocked:
            PROGRESS.set("dns_verify","done",detail="本轮新入口已校验，已有入口保持")
        print("所有已选部署项目已通过本机检查。")
    if PROGRESS is not None:
        PROGRESS.render(running_note=False)
    overview(state,ssh_instructions=False)
    if state.get("native_admin"):
        panel_info(state,authorization=False)
    elif not state.get("remote_panel"):
        print("管理后台 SSH 隧道备用入口见菜单 04。" if task.get("admin") else "管理后台使用所选的 SSH 隧道模式，见菜单 04。")
    total=sum(count for _,count in task["modes"])
    print("本机已登记节点",total-len(missing),"/",total)
    if missing:
        print("待完成节点","、".join(missing))
        print("菜单 03 可查看已就绪的原生订阅及单节点"+("，含兼容订阅。" if state.get("xray_verified") else "。"))
    if expected-set(finished):
        print("附加任务未完成，从菜单 01 继续",", ".join(sorted(expected-set(finished))))
    if session is not None and "aggregate-qr" in finished:
        print("正式聚合地址及二维码见菜单 12 → 3。")
    optional={"cdn":"CDN","tunnel":"Named Tunnel","substore":"Sub-Store","store-admin":"Sub-Store HTTPS",
              "aggregate":"正式聚合","xray":"v2rayNG/v2rayN 订阅"}
    unselected=[label for key,label in optional.items() if key not in expected]
    if unselected:
        print("未选择附加任务","、".join(unselected))
    print("公网及客户端连接需从使用方网络验证。")


def missing_plan(state,modes):
    for code,count in modes:
        for number in range(1,count+1):
            tag,known=node_tags(state,code,number)
            if not known.intersection(state.get("access",{})):
                yield tag


def node_name_migration_preview(state):
    print("只读预览。先核对 Mihomo 策略组、sing-box 选择器及 App 收藏中的旧名引用。")
    identity={**state,"node_naming":"scene","node_titles":{}}
    names=state.get("access",{})
    found=False
    for role in sorted({item["role"] for item in names.values()}):
        known_names={name for name,item in names.items() if item["role"]==role}
        for code in NAMES:
            for number in range(1,9):
                preferred,candidates=node_tags(identity,code,number,role)
                previous=sorted((candidates-{preferred}) & known_names)
                if previous and preferred not in names and len(previous)==1:
                    print(previous[0],"→",preferred)
                    found=True
    if not found:
        print("没有适合自动生成映射的旧版技术名称。自定义名称保持原样。")
    print("保留现有名称最安全。迁移前须同时规划官方入站标签、ViaZen 端口记录及客户端引用。")
    print("不要在官方面板单独重命名 CDN 或 Tunnel 入站，也不要因此重同步防火墙。")


def admin_choice(name,taken):
    mode=ask("后台访问：0 官方原生 HTTPS；1 Nginx 双层认证；2 Nginx 严格白名单；3 仅 SSH",0)
    if mode=="0":
        return {"host":name,"kind":"native"}
    if mode=="3":
        return None
    if mode not in ("1","2"):
        raise Stop("后台访问模式无效。")
    network=None
    if mode=="2":
        network=ipaddress.ip_network(ask("管理员来源公网 IP 或小范围网段"),strict=True)
        if not network.is_global or network.prefixlen<(24 if network.version==4 else 64):
            raise Stop("严格模式需要公网管理员地址或最小允许范围。")
    selected=next((p for p in range(24497,24561) if p not in taken),None)
    if selected is None:
        raise Stop("没有可自动分配的后台端口。")
    print("后台计划",f"https://{name}:{selected}",str(network) if network else "独立认证与登录限速")
    return {"host":name,"port":selected,"network":str(network) if network else None}


def check_native_dashboard(state,*,address=None):
    url=panel_origin(state)+"/"+state["panel_path"]+"/"
    opener=panel_opener(state,address=address)
    with opener.open(url+"login",timeout=6) as reply:
        if reply.status!=200:
            raise Stop("官方 HTTPS 登录页不可用。")
    try:
        with opener.open(url+"apiv2/settings",timeout=6) as reply:
            if json.loads(reply.read(65536)).get("success") is not False:
                raise Stop("官方 API 未明确拒绝未授权请求。")
    except urllib.error.HTTPError as exc:
        if exc.code not in (401,403,404):
            raise


def native_api(state,token=None):
    for attempt in range(24):
        try:
            check_native_dashboard(state)
            break
        except (Stop,OSError,ValueError):
            if attempt==23:
                raise Stop("官方原生后台未通过可信 HTTPS 与未授权访问复查。") from None
            time.sleep(.25)
    return Panel(state,use_initial=True,token=token)


def native_dashboard(state,plan,*,dns_token="",automatic=False,reuse=None):
    require_root()
    firewall_conflict()
    if state.get("remote_panel") or active("viazen-remote-panel.service"):
        raise Stop("请先关闭旧 Nginx 后台，再启用官方原生 HTTPS。")
    if state.get("admin_locked") or state.get("staged"):
        raise Stop("当前有待恢复的后台或节点事务。")
    journal=BASE/"native-admin-transition.json"
    if journal.exists():
        raise Stop("发现未完成的后台切换。请先从菜单 04 恢复。")
    domain=plan["host"]
    protect_domain(domain)
    if ip_identity(domain):
        if state["address"]!=valid_ip(domain,ip_identity(domain).version):
            raise Stop("后台 IP 与安装记录不一致。")
    else:
        verify_direct_dns(host(domain),selected_addresses(state),wait=automatic)
        if domain in (state["domain"],sub_host(state)):
            raise Stop("后台域名需独立。")
    cert,key=CERTS/"fullchain.pem",CERTS/"privkey.pem"
    source="shared-native"
    if ip_identity(domain) and domain==sub_host(state) and state.get("certificate_source"):
        verify_names(cert,key,[domain])
    else:
        directory=CERTS/"native-admin"
        sui_tls_directory(CERTS)
        gid=sui_tls_directory(directory)
        cert,key=directory/"fullchain.pem",directory/"privkey.pem"
        if reuse:
            data,source=reuse
        else:
            data,source=certificate_material([domain],"native-admin",
                email_hint=state.get("wizard",{}).get("email",""),dns_token=dns_token,automatic=automatic,ipv6=ipv6_enabled(state))
        for path,blob in zip((cert,key),data):
            atomic(path,blob,0o640)
            os.chown(path,0,gid)
    verify_sui_tls_access(cert,key)
    panel=Panel(state,use_initial=True)
    old=panel.call("settings")
    configured={"webListen":direct_listen(state),"webDomain":domain,"webCertFile":str(cert),"webKeyFile":str(key)}
    previous={name:old.get(name,"") for name in configured}
    new={**state,"native_admin":{"host":domain,"previous":previous,"certificate_source":source},"admin_locked":True}
    registry=snapshot_acme_registry()
    atomic(journal,json.dumps(new["native_admin"]))
    changing=False
    try:
        refresh_guard(new)
        changing=True
        panel.put("settings","edit",configured)
        operation(["systemctl","restart","s-ui.service"])
        verified=native_api(new,panel.token)
        if any(verified.call("settings").get(name)!=value for name,value in configured.items()):
            raise Stop("官方原生后台配置回读不一致。")
        bound=listeners().get(("tcp",new["panel_port"]),[])
        if not any(address.rsplit(":",1)[0] in {"0.0.0.0","[::]","*"} and '"sui"' in details
                   for address,details in bound):
            raise Stop("官方 HTTPS 后台未确认对所选公网地址族监听。")
        if ipv6_enabled(new):
            check_native_dashboard(new,address="::1")
        if state.get("public"):
            subscription(state,state["client_name"])
        bind_certificate(source,cert,key,"s-ui.service",domain,state["panel_port"])
        new.pop("admin_locked")
        save(new)
        refresh_guard(new)
    except (Stop,OSError,ValueError,KeyboardInterrupt):
        restore_acme_registry(registry)
        refresh_guard(state)
        save(state)
        try:
            if changing:
                try:
                    panel.call("settings")
                    rollback=panel
                except Stop:
                    rollback=Panel(new,use_initial=True,token=panel.token)
                rollback.put("settings","edit",previous)
                operation(["systemctl","restart","s-ui.service"])
            journal.unlink()
        except (Stop,OSError):
            print("公网管理端口保持关闭。请从菜单 04 恢复未完成的原生切换。")
        raise
    journal.unlink()
    panel_info(new,authorization=False)


def manage_dashboard(state):
    journal=BASE/"native-admin-transition.json"
    native=state.get("native_admin")
    if native or journal.exists():
        if not confirm("关闭公网原生 HTTPS 并恢复原 S-UI 监听设置"):
            return
        saved=native or json.loads(journal.read_text())
        blocked={**state,"admin_locked":True}
        refresh_guard(blocked)
        save(blocked)
        outgoing={**state,"native_admin":saved}
        try:
            check_native_dashboard(outgoing)
        except (Stop,OSError,ValueError):
            plain=dict(state)
            plain.pop("native_admin",None)
            client=Panel(plain,use_initial=True)
        else:
            client=Panel(outgoing,use_initial=True)
        client.put("settings","edit",saved["previous"])
        operation(["systemctl","restart","s-ui.service"])
        blocked.pop("native_admin",None)
        blocked.pop("admin_locked")
        refresh_guard(blocked)
        save(blocked)
        journal.unlink(missing_ok=True)
        panel_info(blocked,authorization=False)
        return
    if state.get("remote_panel"):
        old=state["remote_panel"]
        print("当前 Nginx HTTPS",f"{old['domain']}:{old['port']}","· SSH 隧道可作备用")
        action=menu_choice("1 切至官方原生 HTTPS；2 关闭 Nginx 并保留 SSH；0 返回",range(3),0)
        if action=="2":
            remote_panel(state)
        elif action=="1":
            switch_from_nginx(state,old)
        return
    name=ask("独立后台域名或本机公网 IPv4",f"admin-{state['label']}.{state['zone']}" if state.get("zone") else state["address"])
    plan=admin_choice(name,used_ports())
    if plan and confirm("启用指定的 HTTPS 管理方式"):
        if plan.get("kind")=="native":
            native_dashboard(state,plan)
        else:
            remote_panel(state,plan=plan,interactive=True)


def switch_from_nginx(state,old):
    unit="viazen-remote-panel.service"
    domain=old["domain"]
    if not active(unit):
        raise Stop("原 Nginx 服务未运行，请先核对现有入口。")
    if not old.get("shared_native"):
        tree=BASE/"remote-panel"
        data=verify_names(tree/"fullchain.pem",tree/"privkey.pem",[domain])
        source=old.get("certificate_source")
        # v2.0.0 did not record the certificate source on this entry. Recover it
        # only from a matching ACME record for this service and leaf path.
        if not source:
            for item in (ACME/"registry").glob("*.json"):
                config=json.loads(item.read_text())
                if config.get("cert")==str(tree/"fullchain.pem") and config.get("service")==unit:
                    source="acme:"+item.stem
                    break
        reuse=(data,source or "import")
        if reuse[1]=="import":
            print("将复用有效证书。未确认自动续期登记，请在 07 → 2 核对。")
    else:
        reuse=None
    print("新后台",f"https://{url_host(domain)}:{state['panel_port']}/","· 继续使用 S-UI 官方账号")
    print("切换会重启 S-UI 一次，节点和订阅可能短暂中断。旧后台仅在新后台检查通过后停用。")
    print("失败时恢复原 S-UI 设置和 Nginx 入口。请先保留当前 SSH，核对新端口可经云防护访问。")
    if not confirm("切换后台认证并复用本机有效证书"):
        return
    existing=dict(state)
    existing.pop("remote_panel")
    record=ACME/"registry"/(reuse[1][5:]+".json") if reuse and reuse[1].startswith("acme:") else None
    prior=record.read_bytes() if record else None
    operation(["systemctl","stop",unit],name="暂时关闭 Nginx 管理入口")
    try:
        native_dashboard(existing,{"host":domain,"kind":"native"},reuse=reuse)
    except (Stop,OSError,ValueError,KeyboardInterrupt):
        if record:
            atomic(record,prior)
        save(state)
        refresh_guard(state)
        operation(["systemctl","start",unit],name="恢复原 Nginx 管理入口")
        raise
    operation(["systemctl","disable",unit],name="完成旧管理入口停用")


def ensure_web_server_binary(package,units):
    binary=shutil.which(package)
    if binary:
        return binary
    for unit in units:
        if output(["systemctl","show",unit,"-p","LoadState","--value"])!="not-found":
            raise Stop(f"发现已有 {unit} 服务定义但未找到程序，请核对后再重试。")
    masked=[]
    try:
        for unit in units:
            operation(["systemctl","mask","--runtime",unit])
            masked.append(unit)
        operation(["apt-get","update"],timeout=300)
        operation(["apt-get","-o","DPkg::Lock::Timeout=120","install","-y","--no-install-recommends",package],timeout=420)
    finally:
        try:
            for unit in masked:
                if any((directory/unit).is_file() for directory in (Path("/usr/lib/systemd/system"),Path("/lib/systemd/system"))):
                    operation(["systemctl","disable",unit])
        finally:
            for unit in reversed(masked):
                operation(["systemctl","unmask","--runtime",unit],check=False)
    binary=shutil.which(package)
    if not binary:
        raise Stop(f"{package} 未能安装，管理请继续使用 SSH 隧道。")
    return binary


def ensure_nginx():
    return ensure_web_server_binary("nginx",("nginx.service",))


def nginx_auth(authdir,username):
    import grp
    account=grp.getgrnam("www-data")
    if authdir.exists() and not (authdir/".managed").is_file():
        raise Stop("存在未知认证目录，未覆盖。")
    authdir.mkdir(mode=0o750,exist_ok=True); os.chown(authdir,0,account.gr_gid); authdir.chmod(0o750)
    atomic(authdir/".managed","ViaZen\n")
    password=secrets.token_urlsafe(24)
    encoded=subprocess.run(["openssl","passwd","-6","-stdin"],input=(password+"\n").encode(),capture_output=True,check=False)
    if encoded.returncode!=0 or not encoded.stdout.startswith(b"$6$"):
        raise Stop("无法生成外层独立认证凭据。")
    auth=authdir/"users"
    atomic(auth,(username+":").encode()+encoded.stdout,0o640)
    os.chown(auth,0,account.gr_gid)
    return password,auth


def remote_panel(state,*,plan=None,dns_token="",interactive=False):
    if not active("s-ui.service") or not active("viazen-guard.service"):
        raise Stop("需要 S-UI 和本机隔离服务健康运行。")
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
    value=plan["host"] if plan else ask("独立灰云管理子域名，或本站已验证的公网 IP")
    domain=valid_ip(value) if ip_identity(value) else host(value)
    protect_domain(domain)
    if ip_identity(domain):
        if domain!=state["address"]:
            raise Stop("IP 后台须使用 ViaZen 安装时核实的公网 IPv4。")
    elif domain in {state["domain"],sub_host(state),*(i["host"] for i in state.get("ingress",{}).values())}:
        raise Stop("管理域名必须独立。")
    else:
        verify_direct_dns(domain,state["address"])
    if plan is None:
        plan=admin_choice(domain,used_ports())
        if not plan:
            panel_info(state,authorization=False)
            return
        interactive=True
    p=plan["port"]
    if p in used_ports() or state.get("strict_firewall") and p not in state["strict_firewall"]["extra_tcp"]:
        raise Stop("端口已占用，或尚未在默认拒绝策略中显式保留。")
    network=plan["network"]
    source_acl=f"allow 127.0.0.1;\n    allow {network};\n    deny all;" if network else ""
    if interactive and not confirm("启用上述 HTTPS 后台并安装缺失的 Nginx"):
        return
    def bound_to_loopback():
        sockets=listeners().get(("tcp",state["panel_port"]),[])
        return bool(sockets) and all(addr.startswith(("127.","[::1]:")) and '"sui"' in owner for addr,owner in sockets)
    if not bound_to_loopback():
        panel=Panel(state,use_initial=True)
        panel.put("settings","edit",{"webListen":"127.0.0.1"})
        operation(["systemctl","restart","s-ui.service"],name="将原 S-UI 管理端口限制到回环")
        for _ in range(20):
            if bound_to_loopback():
                break
            time.sleep(.25)
        else:
            raise Stop("无法确认原始 S-UI 管理端口仅在回环监听。请使用 SSH 隧道。")
    nginx=ensure_nginx()
    reuse_ip=ip_identity(domain) and state.get("certificate_source") and domain==sub_host(state)
    if reuse_ip:
        verify_names(CERTS/"fullchain.pem",CERTS/"privkey.pem",[domain])
        certificate_source="shared-native"
    else:
        blob,certificate_source=certificate_material([domain],"panel",dns_token=dns_token,
            email_hint=state.get("wizard",{}).get("email","") if not interactive else "",automatic=not interactive)
    password,auth=nginx_auth(Path("/etc/viazen-panel-auth"),"viazen-gate")
    location=BASE/"remote-panel"
    cert,key,conf=(location/n for n in ("fullchain.pem","privkey.pem","nginx.conf"))
    if reuse_ip:
        cert,key=CERTS/"fullchain.pem",CERTS/"privkey.pem"
    else:
        atomic(cert,blob[0]); atomic(key,blob[1])
    native=state["panel_path"]
    atomic(conf,f"""user www-data;
pid /run/viazen-remote-panel.pid;
error_log /dev/null crit;
events {{ worker_connections 64; }}
http {{
  access_log off;
  server_tokens off;
  proxy_buffers 16 16k;
  proxy_busy_buffers_size 32k;
  proxy_max_temp_file_size 0;
  limit_req_zone $binary_remote_addr zone=admin_ip:1m rate=2r/s;
  limit_req_zone $server_name zone=admin_total:1m rate=10r/s;
  limit_req_zone $binary_remote_addr zone=admin_login:1m rate=6r/m;
  limit_req_status 429;
  server {{
    listen 0.0.0.0:{p} ssl;
    server_name {domain};
    ssl_certificate {cert};
    ssl_certificate_key {key};
    ssl_protocols TLSv1.2 TLSv1.3;
    {source_acl}
    auth_basic "ViaZen Admin";
    auth_basic_user_file {auth};
    if ($host != "{domain}") {{ return 421; }}
    location / {{ return 404; }}
    location ^~ /{native}/apiv2/ {{ return 404; }}
    proxy_set_header Host $http_host;
    proxy_set_header X-Forwarded-Proto https;
    proxy_set_header X-Forwarded-For $remote_addr;
    proxy_set_header Authorization "";
    location = /{native}/api/login {{
      limit_req zone=admin_login burst=3 nodelay;
      limit_req zone=admin_total burst=10 nodelay;
      proxy_pass http://127.0.0.1:{state["panel_port"]};
    }}
    location /{native}/ {{
      limit_req zone=admin_ip burst=24 nodelay;
      limit_req zone=admin_total burst=40 nodelay;
      proxy_pass http://127.0.0.1:{state["panel_port"]};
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
ExecReload={nginx} -c {conf} -s reload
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
        bind_certificate(certificate_source,cert,key,"viazen-remote-panel.service",domain,p)
        state["remote_panel"]={"domain":domain,"port":p,"network":network,"shared_native":bool(reuse_ip),
                               "certificate_source":certificate_source}
        save(state)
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
    token=""
    if not ingress(state,role):
        if not state.get("zone"):
            state["zone"]=host(ask("节点及入口所在的授权 DNS 区域"))
            protect_domain(state["zone"])
        entry=entry_options(state,role)
        state.setdefault("ingress",{})[role]=entry
        if role=="cdn":
            token=cloudflare_token(state["zone"])
            check_cloudflare_token(state["zone"],token)
            check_planned_cdn(state,token)
            CF_SESSION_TOKENS[state["zone"]]=token
        token=dns_workflow(state,[role]) or token
        save(state)
    elif role=="cdn" and not any(item["role"]==role for item in state.get("access",{}).values()):
        token=cloudflare_token(state["zone"])
        check_planned_cdn(state,token)
        try:
            dns_api_plan(state["zone"],dns_plan(state,[role]),token,write=False)
        except Stop:
            print("原计划的 CDN 记录尚未通过核对。")
            CF_SESSION_TOKENS[state["zone"]]=token
            token=dns_workflow(state,[role]) or token
    batch(role=role,dns_token=token)


def alias_subscription(state,alias,name):
    path=f"/{state['sub_path']}/{urllib.parse.quote(name,safe='')}"
    return f"https://{alias['host']}:{alias['port']}{path}"


def manage_subscription_alias(state):
    service="viazen-subscription-alias.service"
    unit=UNITS/service
    conf=BASE/"subscription-alias.Caddyfile"
    if alias:=state.get("subscription_alias"):
        for _,name in subscription_targets(state):
            check_direct_subscription(alias_subscription(state,alias,name),selected_addresses(state))
        if confirm("停止第二域名订阅，原 IP 原生订阅保持"):
            operation(["systemctl","disable","--now",service])
            current_state={**state}
            current_state.pop("subscription_alias")
            refresh_guard(current_state)
            save(current_state)
            unit.unlink(missing_ok=True)
            conf.unlink(missing_ok=True)
            operation(["systemctl","daemon-reload"])
        return
    entry=ingress(state,"domain")
    if (not state.get("public") or state.get("staged") or not ip_identity(sub_host(state)) or not entry
            or not any(node["role"]=="domain" for node in state.get("access",{}).values())):
        raise Stop("先从菜单 06 → 3 添加并验证域名节点，再开启第二域名订阅。")
    caddy=shutil.which("caddy")
    if not caddy or unit.exists() or conf.exists():
        raise Stop("需准备可用的系统 Caddy，并核对当前没有此受管服务的冲突。")
    domain=host(entry["host"])
    verify_direct_dns(domain,selected_addresses(state))
    exposed=port(ask("第二域名 HTTPS 订阅独立端口",24497))
    if exposed in used_ports() or exposed in firewall_protected(state,listeners()):
        raise Stop("拟用端口已被占用或受保护。")
    cert,key=(CERTS/"domain"/name for name in ("fullchain.pem","privkey.pem"))
    check_tls(cert,key,domain)
    native=sub_host(state)
    upstream=state["sub_port"]
    subscription(state,state["client_name"])
    names=[name for _,name in subscription_targets(state)]
    if any(not re.fullmatch(r"[A-Za-z0-9_-]{16,96}",name) for name in names) or not re.fullmatch(r"[A-Za-z0-9_-]{1,64}",state["sub_path"]):
        raise Stop("订阅标识不适用第二入口，请核对官方路径。")
    paths=" ".join(f"/{state['sub_path']}/{name}" for name in names)
    if not confirm("发布第二域名 HTTPS 订阅，仅开放已验证的官方订阅路径"):
        return
    bind_address=direct_listen(state)
    atomic(conf,f"""{{
 admin off
 auto_https off
}}
https://{domain}:{exposed} {{
 bind {bind_address}
 tls {{$CREDENTIALS_DIRECTORY}}/fullchain.pem {{$CREDENTIALS_DIRECTORY}}/privkey.pem
 @subscriptions {{
  method GET HEAD
  path {paths}
 }}
 handle @subscriptions {{
  reverse_proxy https://127.0.0.1:{upstream} {{
   header_up Host {url_host(native)}:{upstream}
   header_down -Location
   header_down Cache-Control "private, no-store"
   transport http {{
    tls_server_name {native}
   }}
  }}
 }}
 respond 404
}}
""")
    substore_unit(service,f"""[Unit]
Description=ViaZen read-only second HTTPS subscription name
Requires=viazen-guard.service s-ui.service
After=viazen-guard.service s-ui.service
[Service]
ExecStart={caddy} run --config %d/Caddyfile --adapter caddyfile
LoadCredential=Caddyfile:{conf}
LoadCredential=fullchain.pem:{cert}
LoadCredential=privkey.pem:{key}
Environment=HOME=/run/viazen-subscription-alias
RuntimeDirectory=viazen-subscription-alias
RuntimeDirectoryMode=0700
DynamicUser=yes
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
CapabilityBoundingSet=
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
StandardOutput=null
StandardError=null
[Install]
WantedBy=multi-user.target
""")
    alias={"host":domain,"port":exposed}
    final={**state,"subscription_alias":alias}
    try:
        refresh_guard({**state,"staged":[exposed]})
        operation(["systemctl","daemon-reload"])
        operation(["systemctl","enable","--now",service])
        for attempt in range(15):
            try:
                for name in names:
                    check_direct_subscription(alias_subscription(state,alias,name),selected_addresses(state))
                break
            except Stop:
                if attempt==14:
                    raise
                time.sleep(.3)
        view={**state,"subscription_domain":domain,"sub_port":exposed}
        subscription(view,"viazen-alias-unauthorized",reject=True)
        refresh_guard(final)
        save(final)
    except (Stop,OSError,ValueError,KeyboardInterrupt):
        operation(["systemctl","disable","--now",service],check=False)
        unit.unlink(missing_ok=True)
        conf.unlink(missing_ok=True)
        operation(["systemctl","daemon-reload"],check=False)
        refresh_guard(state)
        raise
    print("原 IP 原生订阅保持。第二域名订阅已通过 HTTPS 下载和私密路径验证，见菜单 03 → 9。")


def migrate_store_admin_domain(state,sub,target_domain,*,dns_token="",automatic=False,dns_wait=False):
    entry=state.get("store_admin")
    if not entry or not sub.get("owned") or not active(STORE_ADMIN_SERVICE):
        raise Stop("需要运行中的受管 Sub-Store HTTPS 后台才能迁移至域名。")
    target_domain=host(target_domain)
    if ip_identity(target_domain):
        raise Stop("目标地址必须为合法域名。")
    protect_domain(target_domain)
    if entry["domain"]==target_domain:
        return state
    if target_domain==sub.get("publication",{}).get("domain"):
        raise Stop("Sub-Store 管理域名与正式聚合域名冲突。")
    nginx=shutil.which("nginx")
    if not nginx:
        raise Stop("缺少现有管理入口使用的 Nginx。")
    check_store_admin_prereqs(nginx)
    location=BASE/"substore-admin"
    conf,chain,key=(location/n for n in ("nginx.conf","fullchain.pem","privkey.pem"))
    auth=Path("/etc/viazen-store-auth/users")
    if conf.is_symlink() or not all(f.is_file() for f in (conf,chain,key,auth)):
        raise Stop("Sub-Store HTTPS 配置、证书或认证文件不完整。")
    use_ipv4=ipv4_enabled(state)
    dual,ipv6_note=store_admin_ipv6_ready(state,target_domain,existing_conf=conf.read_bytes(),network=entry.get("network"))
    if ipv6_note:
        print(ipv6_note)
    if not use_ipv4 and not dual:
        raise Stop(ipv6_note or "纯 IPv6 主机尚未满足目标域名的 IPv6 与 AAAA 条件，已保留原配置。")
    expected_addrs=selected_addresses(state) if (dual or not use_ipv4) else (state["address"],)
    verify_direct_dns(target_domain,expected_addrs,wait=bool(automatic or dns_wait))
    blob,source=certificate_material([target_domain],"store-admin",dns_token=dns_token,
                                     email_hint=state.get("wizard",{}).get("email","") if automatic else "",
                                     automatic=automatic,ipv6=dual)
    originals={f:f.read_bytes() for f in (conf,chain,key)}
    reg_snap=snapshot_acme_registry()
    state_before=json.loads(json.dumps(state))
    guard_changed=False
    state_saved=False
    p=entry["port"]
    desired=store_admin_config(target_domain,p,entry.get("network"),sub["port"],chain,key,auth,ipv6=dual,ipv4=use_ipv4).encode()
    try:
        atomic(chain,blob[0]); atomic(key,blob[1]); atomic(conf,desired)
        operation([nginx,"-t","-c",conf],name="核验域名化后的 Sub-Store 管理与分享配置")
        operation(["systemctl","reload",STORE_ADMIN_SERVICE])
        password=private_record(STORE_ADMIN_PASSWORD)
        pwd=password.strip() if password else None
        for attempt in range(12):
            try:
                store_admin_https_probe(target_domain,p,sub,pwd,nginx=nginx,chain=chain,key=key,positive_share=True)
                break
            except (Stop,OSError,http.client.HTTPException):
                if attempt==11:
                    raise
                time.sleep(.25)
        bind_certificate(source,chain,key,STORE_ADMIN_SERVICE,target_domain,p)
        updated={**state,"store_admin":{**entry,"domain":target_domain,"certificate_source":source,"ipv6":bool(dual)}}
        guard_changed=True
        refresh_guard(updated)
        state_saved=True
        save(updated)
        return updated
    except (Stop,OSError,ValueError,http.client.HTTPException,KeyboardInterrupt):
        for f,data in originals.items():
            atomic(f,data)
        operation(["systemctl","reload",STORE_ADMIN_SERVICE],check=False)
        restore_acme_registry(reg_snap)
        if state_saved:
            try: save(state_before)
            except (Stop,OSError): pass
        if guard_changed:
            try: refresh_guard(state_before)
            except (Stop,OSError): pass
        raise


def migrate_aggregate_domain(state,sub,target_domain,*,dns_token="",automatic=False,dns_wait=False):
    pub=sub.get("publication")
    if not pub or not sub.get("owned") or not active("viazen-aggregate.service"):
        raise Stop("需要运行中的受管正式聚合服务才能迁移至域名。")
    if pub.get("origin_nets"):
        raise Stop("当前正式聚合使用橙云回源，不能直接按灰云域名迁移，已保留原配置。")
    target_domain=host(target_domain)
    if ip_identity(target_domain):
        raise Stop("目标地址必须为合法域名。")
    protect_domain(target_domain)
    if pub["domain"]==target_domain:
        return sub
    if target_domain==state.get("store_admin",{}).get("domain"):
        raise Stop("正式聚合域名与 Sub-Store 管理域名冲突。")
    nginx=shutil.which("nginx")
    if not nginx:
        raise Stop("缺少现有聚合入口使用的 Nginx。")
    location=BASE/"aggregate"
    conf,chain,key=(location/n for n in ("nginx.conf","fullchain.pem","privkey.pem"))
    if conf.is_symlink() or not all(f.is_file() for f in (conf,chain,key)):
        raise Stop("正式聚合配置或证书文件不完整。")
    addresses=tuple(pub.get("origin_addresses",[pub.get("origin_address",state["address"])]))
    verify_direct_dns(target_domain,addresses,wait=bool(automatic or dns_wait))
    blob,source=certificate_material([target_domain],"aggregate",dns_token=dns_token,
                                     email_hint=state.get("wizard",{}).get("email","") if automatic else "",
                                     automatic=automatic,ipv6=any(":" in a for a in addresses))
    originals={f:f.read_bytes() for f in (conf,chain,key)}
    reg_snap=snapshot_acme_registry()
    sub_before=SUBSTATE.read_bytes()
    sub_saved=False
    old_domain=pub["domain"]
    exposed=pub["port"]
    old_conf=originals[conf].decode()
    server_marker=f"server_name {old_domain};"
    url_marker=f"https://{url_host(old_domain)}:{exposed}/"
    enabled_cols=[rec for rec in pub.get("collections",{}).values() if rec.get("enabled") and rec.get("secret")]
    if old_conf.count(server_marker)!=1 or (enabled_cols and old_conf.count(url_marker)<len(enabled_cols)):
        raise Stop("正式聚合 Nginx 配置结构与受管模板不一致（可能已人工修改），已拒绝自动迁移并保留原配置。")
    updated_conf=old_conf.replace(server_marker,f"server_name {target_domain};",1)
    updated_conf=updated_conf.replace(url_marker,f"https://{target_domain}:{exposed}/")
    if updated_conf==old_conf:
        raise Stop("未能安全替换正式聚合配置中的旧主机名，已保留原配置。")
    try:
        atomic(chain,blob[0]); atomic(key,blob[1]); atomic(conf,updated_conf)
        operation([nginx,"-t","-c",conf],name="核验域名化后的正式聚合配置")
        operation(["systemctl","restart","viazen-aggregate.service"])
        for _ in range(15):
            try:
                readiness({"host":target_domain},exposed)
                break
            except OSError:
                time.sleep(.2)
        else:
            raise Stop("未通过域名化后的正式聚合 HTTPS 身份验证。")
        checks=[("/api/subs",404)]
        for rec in pub.get("collections",{}).values():
            if rec.get("enabled") and rec.get("secret"):
                checks.append(("/"+rec["secret"]+"/uri",200))
        ctx=ssl.create_default_context()
        for route,expected in checks:
            with ctx.wrap_socket(socket.create_connection(("127.0.0.1",exposed),timeout=8),server_hostname=target_domain) as sock:
                sock.sendall(f"GET {route} HTTP/1.1\r\nHost: {target_domain}\r\nConnection: close\r\n\r\n".encode("ascii"))
                reply=http.client.HTTPResponse(sock)
                reply.begin()
                if reply.status!=expected or (expected==200 and "no-store" not in (reply.getheader("Cache-Control") or "")):
                    raise Stop("域名化后的正式聚合下载或路径隔离复验失败。")
        bind_certificate(source,chain,key,"viazen-aggregate.service",target_domain,exposed)
        updated_sub={**sub,"publication":{**pub,"domain":target_domain,"certificate_source":source,"zone":state.get("zone","")}}
        atomic(SUBSTATE,json.dumps(updated_sub))
        sub_saved=True
        return updated_sub
    except (Stop,OSError,ValueError,http.client.HTTPException,KeyboardInterrupt):
        for f,data in originals.items():
            atomic(f,data)
        operation(["systemctl","restart","viazen-aggregate.service"],check=False)
        restore_acme_registry(reg_snap)
        if sub_saved:
            try: atomic(SUBSTATE,sub_before)
            except (Stop,OSError): pass
        raise


def upgrade_ip_to_domain(state):
    if not ip_identity(state["domain"]):
        raise Stop("当前部署已是域名模式，无需执行无域名升级。")
    if not state.get("public") or state.get("staged"):
        raise Stop("现有 IP 原生订阅未就绪或存在未恢复批次，请先修复后再升级。")
    subscription(state,state["client_name"])
    print("将按可续接分阶段流程升级为域名部署：原有 IP 节点、IP 原生订阅与集合密文保持不变；如中途受阻可安全重跑 07 → 5 续接。")
    prev_mig=state.get("domain_migration") or {}
    steps=dict(prev_mig.get("steps") or {})
    origin_ip=prev_mig.get("origin_ip") or state["domain"]

    def save_mig(cur,overall="进行中"):
        merged={**cur,"domain_migration":{"origin_ip":origin_ip,"zone":cur.get("zone",""),"steps":dict(steps),"overall":overall}}
        save(merged)
        return merged

    def print_summary(overall):
        labels={
            "zone":"根域名区域","domain_dns":"域名节点 DNS","domain_nodes":"域名节点部署",
            "subscription_alias":"第二域名原生订阅","store_admin_dns":"Sub-Store 管理 DNS",
            "store_admin_migrate":"Sub-Store 管理迁移","aggregate_dns":"正式聚合 DNS",
            "aggregate_migrate":"正式聚合迁移",
        }
        status_text={
            "done":"已完成","skipped":"用户主动跳过","waiting_dns":"等待 DNS 生效",
            "waiting_cert":"等待证书就绪","pending":"待续接","failed":"失败（已保留原 IP 服务）",
            "not_applicable":"不适用",
        }
        print(f"无域名升级为域名部署状态：{overall}")
        for key,title in labels.items():
            if key in steps:
                print(f"  - {title}：{status_text.get(steps[key],steps[key])}")

    def is_dns_pending(err):
        text=str(err)
        return any(k in text for k in ("DNS","解析","灰云"))

    def ensure_role_dns(cur,role,target_domain,expected_addrs):
        want={ip_identity(a).compressed for a in expected_addrs if ip_identity(a)}
        got={ip_identity(a).compressed for a in dns_addresses(target_domain) if ip_identity(a)}
        if got and got==want:
            return "done","",False
        planned_state={**cur,"migration_hosts":{**(cur.get("migration_hosts") or {}),role:target_domain}}
        try:
            created_tok=dns_workflow(planned_state,[role])
        except Stop as err:
            print(err)
            return "cancelled","",False
        got2={ip_identity(a).compressed for a in dns_addresses(target_domain) if ip_identity(a)}
        status="done" if got2 and got2==want else "waiting_dns"
        return status,created_tok or "",bool(created_tok)

    if not state.get("zone"):
        zone=host(ask("授权的根域名区域（例如 example.com）"))
        protect_domain(zone)
        state={**state,"zone":zone}
        steps["zone"]="done"
        state=save_mig(state)
    else:
        steps["zone"]="done"

    # Phase 1: Domain ingress DNS + domain nodes
    if ingress(state,"domain") and any(node.get("role")=="domain" for node in state.get("access",{}).values()):
        steps["domain_dns"]="done"
        steps["domain_nodes"]="done"
    else:
        if not ingress(state,"domain"):
            entry=entry_options(state,"domain")
            state.setdefault("ingress",{})["domain"]=entry
            state=save_mig(state)
        dom_host=ingress(state,"domain")["host"]
        dns_st,token,_=ensure_role_dns(state,"domain",dom_host,selected_addresses(state))
        if dns_st=="cancelled":
            steps["domain_dns"]="waiting_dns"
            steps["domain_nodes"]="pending"
            state=save_mig(state,"部分完成（待续接）")
            subscription(state,state["client_name"])
            print_summary("部分完成（待续接）")
            print("已取消当前 DNS 配置；原 IP 节点与 IP 原生订阅保持可用，后续可重跑 07 → 5 续接。")
            return state
        steps["domain_dns"]=dns_st
        state=save_mig(state)
        try:
            batch(role="domain",dns_token=token)
            state=current()
            steps["domain_dns"]="done"
            steps["domain_nodes"]="done"
            state=save_mig(state)
        except PrerequisitePending as pending_err:
            steps["domain_nodes"]="waiting_dns" if is_dns_pending(pending_err) else "waiting_cert"
            if is_dns_pending(pending_err):
                steps["domain_dns"]="waiting_dns"
            state=save_mig(current(),"部分完成（待续接）")
            subscription(state,state["client_name"])
            print_summary("部分完成（待续接）")
            print("原 IP 节点与 IP 原生订阅仍正常；待前置条件就绪后可重跑 07 → 5 续接：",pending_err)
            return state
        except (Stop,OSError,ValueError,http.client.HTTPException):
            steps["domain_nodes"]="failed"
            state=save_mig(current(),"部分完成（待续接）")
            subscription(state,state["client_name"])
            print_summary("部分完成（待续接）")
            raise

    # Phase 2: Second-domain native subscription alias
    if state.get("subscription_alias"):
        steps["subscription_alias"]="done"
    elif confirm("为当前部署开通第二域名原生 HTTPS 订阅（保留原 IP 原生订阅）"):
        try:
            manage_subscription_alias(state)
            state=current()
            steps["subscription_alias"]="done" if state.get("subscription_alias") else "skipped"
            state=save_mig(state)
        except (Stop,OSError,ValueError,http.client.HTTPException):
            steps["subscription_alias"]="failed"
            state=save_mig(current(),"部分完成（待续接）")
            subscription(state,state["client_name"])
            print_summary("部分完成（待续接）")
            raise
    else:
        steps["subscription_alias"]="skipped"
        state=save_mig(state)

    # Phase 3 & 4: Sub-Store HTTPS admin & formal aggregate domain migration
    sub=json.loads(SUBSTATE.read_text()) if SUBSTATE.is_file() else {}
    if sub.get("owned") and (sa:=state.get("store_admin")):
        if not ip_identity(sa["domain"]):
            steps["store_admin_dns"]="done"
            steps["store_admin_migrate"]="done"
        else:
            target=store_admin_host(state)
            if confirm(f"将 Sub-Store HTTPS 后台从 {sa['domain']} 升级至域名 {target}（保留密码、端口、来源与集合）"):
                exp_addrs=selected_addresses(state) if (ipv6_enabled(state) and not sa.get("network")) else (state["address"],)
                dns_st,token,auto_dns=ensure_role_dns(state,"store-admin",target,exp_addrs)
                steps["store_admin_dns"]="waiting_dns" if dns_st=="cancelled" else dns_st
                if dns_st!="done" and not auto_dns:
                    steps["store_admin_migrate"]="pending"
                    state=save_mig(state,"部分完成（待续接）")
                else:
                    try:
                        state=migrate_store_admin_domain(state,sub,target,dns_token=token,dns_wait=auto_dns)
                        steps["store_admin_dns"]="done"
                        steps["store_admin_migrate"]="done"
                        state=save_mig(state)
                    except PrerequisitePending as pending_err:
                        if is_dns_pending(pending_err):
                            steps["store_admin_dns"]="waiting_dns"
                            steps["store_admin_migrate"]="pending"
                        else:
                            steps["store_admin_dns"]="done"
                            steps["store_admin_migrate"]="waiting_cert"
                        state=save_mig(current(),"部分完成（待续接）")
                    except (Stop,OSError,ValueError,http.client.HTTPException):
                        steps["store_admin_migrate"]="failed"
                        state=save_mig(current(),"部分完成（待续接）")
                        subscription(state,state["client_name"])
                        print_summary("部分完成（待续接）")
                        raise
            else:
                steps["store_admin_dns"]="skipped"
                steps["store_admin_migrate"]="skipped"
                state=save_mig(state)
    else:
        steps["store_admin_dns"]="not_applicable"
        steps["store_admin_migrate"]="not_applicable"

    sub=json.loads(SUBSTATE.read_text()) if SUBSTATE.is_file() else {}
    if sub.get("owned") and (pub:=sub.get("publication")):
        if not ip_identity(pub["domain"]):
            steps["aggregate_dns"]="done"
            steps["aggregate_migrate"]="done"
        else:
            suggested=host(f"merge-{state['label']}.{state['zone']}")
            if confirm(f"将正式聚合发布从 {pub['domain']} 升级至域名 {suggested}（保留原有私密 Token 与集合）"):
                exp_addrs=tuple(pub.get("origin_addresses",[pub.get("origin_address",state["address"])]))
                dns_st,token,auto_dns=ensure_role_dns(state,"aggregate",suggested,exp_addrs)
                steps["aggregate_dns"]="waiting_dns" if dns_st=="cancelled" else dns_st
                if dns_st!="done" and not auto_dns:
                    steps["aggregate_migrate"]="pending"
                    state=save_mig(state,"部分完成（待续接）")
                else:
                    try:
                        sub=migrate_aggregate_domain(state,sub,suggested,dns_token=token,dns_wait=auto_dns)
                        steps["aggregate_dns"]="done"
                        steps["aggregate_migrate"]="done"
                        state=save_mig(state)
                    except PrerequisitePending as pending_err:
                        if is_dns_pending(pending_err):
                            steps["aggregate_dns"]="waiting_dns"
                            steps["aggregate_migrate"]="pending"
                        else:
                            steps["aggregate_dns"]="done"
                            steps["aggregate_migrate"]="waiting_cert"
                        state=save_mig(current(),"部分完成（待续接）")
                    except (Stop,OSError,ValueError,http.client.HTTPException):
                        steps["aggregate_migrate"]="failed"
                        state=save_mig(current(),"部分完成（待续接）")
                        subscription(state,state["client_name"])
                        print_summary("部分完成（待续接）")
                        raise
            else:
                steps["aggregate_dns"]="skipped"
                steps["aggregate_migrate"]="skipped"
                state=save_mig(state)
    else:
        steps["aggregate_dns"]="not_applicable"
        steps["aggregate_migrate"]="not_applicable"

    subscription(state,state["client_name"])
    active_statuses=[v for v in steps.values() if v!="not_applicable"]
    if any(v in ("failed","pending","waiting_dns","waiting_cert") for v in active_statuses):
        overall="部分完成（待续接）"
    elif any(v=="skipped" for v in active_statuses):
        overall="部分完成（含用户主动跳过项）"
    else:
        overall="全部完成"
    state=save_mig(state,overall)
    print_summary(overall)
    if overall=="全部完成":
        print("原有 IP 节点与原 IP 订阅保持可用，新增域名入口见菜单 03 → 9 与 05 → 6 / 11。")
    else:
        print("原有 IP 节点与原 IP 订阅保持可用；后续可随时再次运行菜单 07 → 5 续接未完成项。")
    return state


def restore_terminal():
    descriptor=os.environ.get("VIAZEN_TTY")
    if not descriptor:
        raise Stop("请在有交互终端的 SSH 会话运行 bash viazen.sh，或用 status 查看状态。")
    os.dup2(int(descriptor),0)
    sys.stdin=os.fdopen(0,"r",encoding="utf-8",errors="strict",closefd=False)


BP_RUNTIME='"""ViaZen browser-only proxy engine. No S-UI, nodes or subscriptions access."""\nimport asyncio, base64, binascii, hashlib, hmac, ipaddress, json, logging\nimport os, re, socket, ssl, sys, time\nfrom pathlib import Path\n\nMAX = 96\nLOW_MAX = 64\nSOCKS_MAX = 48\nWARM_PENDING = 64\nLOW_WARM_PENDING = 32\nWARM_MAX_PEER_PENDING = 64\nWARM_BURST = 128\nWARM_RATE = 32\nWARM_PEER_BURST = 96\nWARM_PEER_RATE = 24\nDNS_CONCURRENCY = 16\nMAX_PENDING = 16\nMAX_PEER_PENDING = 8\nMAX_SOURCES = 12\nMAX_TRACKED = 1024\nHANDSHAKE_TIMEOUT = 8\nFAIL_WINDOW = 60\nPEER_FAIL_LIMIT = 8\nPEER_BAN = 120\nGLOBAL_FAIL_LIMIT = 96\nGLOBAL_COOLDOWN = 30\nTRUST_TTL = 600\nADMISSION_BURST = 32\nADMISSION_RATE = 8\nPEER_BURST = 16\nPEER_RATE = 4\nBUCKET_TTL = 120\nEXTRA_DENY = tuple(map(ipaddress.ip_network, (\n    \'0.0.0.0/8\',\'10.0.0.0/8\',\'100.64.0.0/10\',\'127.0.0.0/8\',\'169.254.0.0/16\',\n    \'172.16.0.0/12\',\'192.0.0.0/24\',\'192.0.2.0/24\',\'192.88.99.0/24\',\'192.168.0.0/16\',\n    \'198.18.0.0/15\',\'198.51.100.0/24\',\'203.0.113.0/24\',\n    \'224.0.0.0/4\',\'240.0.0.0/4\',\'64:ff9b::/96\',\'64:ff9b:1::/48\',\'2001::/23\',\n    \'2002::/16\',\'3fff::/20\',\'5f00::/16\',\'ff00::/8\')))\nNAME=re.compile(r\'(?=.{1,253}\\Z)(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\\.)+[A-Za-z](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\\Z\')\ndef addr(x):return ipaddress.ip_address(x)\ndef global_ip(x):\n    return x.is_global and not x.is_multicast and not x.is_reserved and not any(x in n for n in EXTRA_DENY) and not getattr(x,\'ipv4_mapped\',None)\ndef dest_name(host):\n    if not isinstance(host,str) or not host.isascii() or \'%\' in host:raise ValueError(\'host\')\n    try:return str(addr(host))\n    except ValueError:\n        if not NAME.fullmatch(host) or host.lower().endswith((\'.local\',\'.localhost\',\'.internal\',\'.home.arpa\',\'.lan\')):raise ValueError(\'name\')\n        return host.lower()\ndef authority(x):\n    m=re.fullmatch(r\'(?:\\[([0-9a-fA-F:]+)\\]|([a-zA-Z0-9.-]+)):([0-9]{1,5})\',x)\n    if m is None:raise ValueError(\'authority\')\n    return dest_name(m[1] or m[2]),int(m[3])\nFAMILIES={"ipv4":(4,),"ipv6":(6,),"dual":(4,6)}\ndef rate_key(peer):\n    ip=addr(peer)\n    return str(ipaddress.ip_network((ip,64),strict=False)) if ip.version==6 else peer\ndef host_memory():\n    # Estimation only; the service\'s existing MemoryMax/TasksMax/NOFILE remain unchanged.\n    # Clamp by enclosing cgroup limit (exclude the unit\'s own 128MiB policy).\n    try:\n        host=int(re.search(r\'^MemTotal:\\s+(\\d+)\',Path(\'/proc/meminfo\').read_text(),re.M)[1])*1024\n        for line in Path(\'/proc/self/cgroup\').read_text().splitlines():\n            hierarchy,controllers,relative=line.split(\':\',2)\n            if \'memory\' in controllers.split(\',\'):return 0\n            if hierarchy!=\'0\' or controllers:continue\n            tree=Path(\'/sys/fs/cgroup\');p=tree/relative.lstrip(\'/\')\n            if p==tree and (p/\'memory.max\').is_file():\n                v=(p/\'memory.max\').read_text().strip()\n                if v!=\'max\':host=min(host,int(v))\n            for parent in p.parents:\n                if parent!=tree and tree not in parent.parents:break\n                v=(parent/\'memory.max\').read_text().strip() if (parent/\'memory.max\').is_file() else \'max\'\n                if v!=\'max\':host=min(host,int(v))\n        return host\n    except (OSError,ValueError,TypeError,AttributeError,IndexError):\n        return 0  # conservative when /proc or cgroup cannot be verified\n\nclass Policy:\n    def __init__(self, conf):\n        self.denied={addr(x) for x in conf.get(\'deny_addresses\',[])}\n        self.host=conf[\'host\'].lower().rstrip(\'.\')\n        self.mode=conf[\'mode\'];self.public=self.mode==\'https\'\n        self.entry=conf.get("entry_family","ipv4");self.exit=conf.get("exit_family","dual")\n        if self.entry not in FAMILIES or self.exit not in FAMILIES:raise ValueError("invalid address family")\n        if not self.public and ("entry_family" in conf or "exit_family" in conf):raise ValueError("family controls HTTPS only")\n        self.access_mode=conf.get(\'access_mode\',\'strict\')\n        if self.mode not in (\'https\',\'socks5\') or self.access_mode not in (\'strict\',\'flexible\'):\n            raise ValueError(\'unsupported mode\')\n        if self.mode==\'socks5\':\n            if \'access_mode\' in conf or \'allowed_sources\' in conf or ipaddress.ip_network(conf[\'allow\'])!=ipaddress.ip_network(\'127.0.0.1/32\'):\n                raise ValueError(\'SOCKS5 must use loopback strict mode\')\n            self.sources=(ipaddress.ip_network(\'127.0.0.1/32\'),)\n        else:\n            modern=\'access_mode\' in conf or \'allowed_sources\' in conf\n            if modern and not (\'access_mode\' in conf and \'allowed_sources\' in conf):raise ValueError(\'incomplete policy\')\n            values=conf.get(\'allowed_sources\',[conf.get(\'allow\',\'\')])\n            if not isinstance(values,list) or len(values)>MAX_SOURCES:raise ValueError(\'source list\')\n            nets=[]\n            for value in values:\n                if not isinstance(value,str):raise ValueError(\'source\')\n                n=ipaddress.ip_network(value,strict=True)\n                if n.version not in FAMILIES[self.entry] or n.prefixlen<(24 if n.version==4 else 64) or not global_ip(n.network_address) or not global_ip(n.broadcast_address):\n                    raise ValueError(\'source\')\n                if modern and str(n)!=value:raise ValueError(\'noncanonical source\')\n                if n not in nets:nets.append(n)\n            if modern and conf.get(\'allow\')!=(str(nets[0]) if nets else \'\'):raise ValueError(\'legacy source mismatch\')\n            if self.access_mode==\'strict\' and not nets:raise ValueError(\'strict source list required\')\n            self.sources=tuple(nets)\n        self.user=conf[\'user\'];self.digest=conf[\'digest\']\n        if not isinstance(self.user,str) or not 1<=len(self.user)<=64 or not isinstance(self.digest,str) or not re.fullmatch(\'[0-9a-f]{64}\',self.digest):\n            raise ValueError(\'invalid credential\')\n        self.n=0;self.pending=0;self.pending_by={};self.attempts={};self.trusted={};self.buckets={}\n        self.global_window=time.monotonic()+FAIL_WINDOW;self.global_bad=0;self.denied_until=0\n        self.bucket=(float(ADMISSION_BURST),time.monotonic())\n        self.last_cleanup=0;self.events={};self.last_event=time.monotonic()\n        self.profile=("standard" if host_memory()>=768*1024**2 else "conservative") if self.public else "loopback"\n        self.max_total=MAX if self.profile=="standard" else LOW_MAX if self.public else SOCKS_MAX\n        self.max_warm=WARM_PENDING if self.profile=="standard" else LOW_WARM_PENDING if self.public else 0\n        self.warm_bucket=(float(WARM_BURST),time.monotonic());self.warm_buckets={}\n        self.pending_cold=0;self.pending_warm=0;self.pending_lanes={};self.tickets={}\n        self.high_n=0;self.high_pending=0;self.dns_slots=asyncio.Semaphore(DNS_CONCURRENCY)\n    def source_allowed(self,peer):\n        ip=addr(peer)\n        if self.mode==\'socks5\':return ip==addr(\'127.0.0.1\')\n        return ip.version in FAMILIES[self.entry] and global_ip(ip) and (self.access_mode==\'flexible\' or any(ip in n for n in self.sources))\n    def readiness_peer(self,peer):\n        return self.mode==\'https\' and addr(peer) in (addr(\'127.0.0.1\'),addr(\'::1\'))\n    def event(self,key,now=None):\n        # Finite internal keys only, no credentials, IPs, users, target hosts, URLs or raw errors.\n        self.events[key]=min(self.events.get(key,0)+1,1000000)\n    def report(self):\n        logging.getLogger(\'viazen-browser\').info(\n            "browser pressure v1 profile=%s total=%d active=%d cold_pending=%d warm_pending=%d peak_total=%d peak_pending=%d cap_total=%d cap_cold=%d cap_warm=%d counters %s",\n            self.profile,self.n,self.n-self.pending,self.pending_cold,self.pending_warm,self.high_n,self.high_pending,\n            self.max_total,MAX_PENDING,self.max_warm,\',\'.join(f\'{k}={v}\' for k,v in sorted(self.events.items())) or \'none\')\n        self.events.clear();self.high_n=self.n;self.high_pending=self.pending\n    async def report_loop(self):\n        self.report();idle_rounds=0\n        while True:\n            await asyncio.sleep(30)\n            idle_rounds+=1\n            if self.events or self.n or self.high_n or idle_rounds>=10:\n                self.report();idle_rounds=0\n    def cleanup(self,now):\n        if now-self.last_cleanup<30:return\n        self.last_cleanup=now\n        self.attempts={k:v for k,v in self.attempts.items() if max(v[0],v[2])>now}\n        self.trusted={k:v for k,v in self.trusted.items() if v>now}\n        self.buckets={k:v for k,v in self.buckets.items() if now-v[1]<BUCKET_TTL}\n        self.warm_buckets={k:v for k,v in self.warm_buckets.items() if now-v[1]<BUCKET_TTL}\n    def peer_blocked(self,peer,now):\n        _,_,ban=self.attempts.get(rate_key(peer),(0,0,0))\n        return ban>now or (self.denied_until>now and self.trusted.get(peer,0)<=now)\n    @staticmethod\n    def replenish(bucket,now,burst,rate):\n        tokens,prev=bucket\n        return min(float(burst),tokens+max(0,now-prev)*rate),now\n    def reserve(self,peer,ticket=None):\n        now=time.monotonic();self.cleanup(now)\n        if not (self.source_allowed(peer) or self.readiness_peer(peer)):\n            self.event(\'source-rejected\');return False\n        if self.peer_blocked(peer,now) and not self.readiness_peer(peer):\n            self.event(\'auth-cooldown\');return False\n        warm=self.public and self.trusted.get(peer,0)>now and not self.readiness_peer(peer)\n        key=rate_key(peer);lane=\'warm\' if warm else \'cold\';lk=(lane,key)\n        pending=self.pending_warm if warm else self.pending_cold\n        cap=self.max_warm if warm else MAX_PENDING\n        peer_cap=min(WARM_MAX_PEER_PENDING,self.max_warm) if warm else MAX_PEER_PENDING\n        # Cold unauthenticated connections cannot consume the reserved warm pending capacity.\n        # Both lanes share the same hard total; every admitted TLS connection still authenticates.\n        if self.n>=self.max_total:\n            self.event(\'capacity-total\');return False\n        if pending>=cap or self.pending_lanes.get(lk,0)>=peer_cap:\n            self.event(\'capacity-\'+lane);return False\n        bins=self.warm_buckets if warm else self.buckets\n        if key not in bins and len(bins)>=MAX_TRACKED:\n            self.event(\'bucket-cap-\'+lane);return False\n        gb=self.warm_bucket if warm else self.bucket\n        burst,rate=((WARM_BURST,WARM_RATE) if self.profile==\'standard\' else (64,16)) if warm else (ADMISSION_BURST,ADMISSION_RATE)\n        pb,pr=((WARM_PEER_BURST,WARM_PEER_RATE) if self.profile==\'standard\' else (48,12)) if warm else (PEER_BURST,PEER_RATE)\n        g,_=self.replenish(gb,now,burst,rate)\n        t,_=self.replenish(bins.get(key,(float(pb),now)),now,pb,pr)\n        if g<1 or t<1:\n            self.event(\'admission-rate-\'+lane);return False\n        if warm:self.warm_bucket=(g-1,now)\n        else:self.bucket=(g-1,now)\n        bins[key]=(t-1,now)\n        if ticket is None:ticket=object()\n        self.tickets[ticket]=(peer,key,lane)\n        self.pending_lanes[lk]=self.pending_lanes.get(lk,0)+1\n        self.n+=1;self.pending+=1;self.pending_by[key]=self.pending_by.get(key,0)+1\n        if warm:self.pending_warm+=1\n        else:self.pending_cold+=1\n        self.high_n=max(self.high_n,self.n);self.high_pending=max(self.high_pending,self.pending)\n        self.event(\'accepted-\'+lane)\n        return True\n    def authenticated(self,peer,ticket=None):\n        if ticket is None:ticket=next(k for k,v in self.tickets.items() if v[0]==peer)\n        _,key,lane=self.tickets.pop(ticket);lk=(lane,key)\n        if lane==\'warm\':self.pending_warm-=1\n        else:self.pending_cold-=1\n        self.pending-=1\n        for table,k in ((self.pending_by,key),(self.pending_lanes,lk)):\n            n=table[k]-1\n            if n:table[k]=n\n            else:table.pop(k,None)\n    def release(self,peer,pending,ticket=None):\n        self.n-=1\n        if pending:self.authenticated(peer,ticket)\n    def auth(self,user,password):\n        if not(isinstance(user,str) and isinstance(password,str)) or len(user)>64 or len(password)>128:return False\n        return (hmac.compare_digest(user.encode(),self.user.encode()) &\n                hmac.compare_digest(hashlib.sha256(password.encode()).hexdigest(), self.digest))\n    def login(self,peer,user,password):\n        now=time.monotonic();self.cleanup(now)\n        if self.peer_blocked(peer,now):return False\n        until,bad,ban=self.attempts.get(rate_key(peer),(0,0,0))\n        if until<=now:bad=0;until=now+FAIL_WINDOW\n        if self.auth(user,password):\n            # Good credentials from one IPv6 address cannot erase a sibling\'s /64 failure budget.\n            if addr(peer).version==4:self.attempts.pop(rate_key(peer),None)\n            self.event(\'auth-ok\')\n            if peer in self.trusted or len(self.trusted)<MAX_TRACKED:self.trusted[peer]=now+TRUST_TTL\n            return True\n        self.event(\'auth-bad\')\n        if rate_key(peer) in self.attempts or len(self.attempts)<MAX_TRACKED:\n            bad+=1\n            if bad>=PEER_FAIL_LIMIT:\n                ban=now+PEER_BAN;self.event(\'peer-ban\',now)\n            self.attempts[rate_key(peer)]=(until,bad,ban)\n        # Count even new peers if the finite tracking map is saturated. Fixed\n        # global cooldown never slides on rejected attempts. Known peers still\n        # require valid credentials and remain subject to their own ban.\n        if self.denied_until<=now:\n            if self.global_window<=now:\n                self.global_window=now+FAIL_WINDOW;self.global_bad=0\n            self.global_bad+=1\n            if self.global_bad>=GLOBAL_FAIL_LIMIT:\n                self.denied_until=now+GLOBAL_COOLDOWN;self.global_window=self.denied_until+FAIL_WINDOW\n                self.global_bad=0;self.event(\'global-cooldown\',now)\n        return False\n    async def lookup(self,host,port,**kw):\n        await asyncio.wait_for(self.dns_slots.acquire(),6)\n        try:\n            task=asyncio.ensure_future(asyncio.get_running_loop().getaddrinfo(host,port,**kw))\n        except BaseException:\n            self.dns_slots.release();raise\n        def done(t):\n            self.dns_slots.release()\n            if not t.cancelled():t.exception()\n        task.add_done_callback(done)\n        # Don\'t release the DNS permit while the actual resolver is still running after cancellation/timeout.\n        return await asyncio.wait_for(asyncio.shield(task),6)\n    async def resolve(self,host,port):\n        host=dest_name(host)\n        if port not in (80,443):self.event(\'target-port\');raise PermissionError(\'web destinations only\')\n        if host==self.host:self.event(\'target-denied\');raise PermissionError(\'self\')\n        loop=asyncio.get_running_loop()\n        try:answers=await self.lookup(host,port,type=socket.SOCK_STREAM,proto=socket.IPPROTO_TCP)\n        except (OSError,TimeoutError):self.event(\'dns-failure\');raise\n        own=set(self.denied)\n        if self.public:\n            try:\n                for a in await self.lookup(self.host,0,type=socket.SOCK_STREAM):own.add(addr(a[4][0]))\n            except (OSError,TimeoutError):self.event(\'dns-failure\');raise\n        out=[]\n        for af,typ,proto,_,sa in answers:\n            ip=addr(sa[0])\n            if af not in (socket.AF_INET,socket.AF_INET6) or not global_ip(ip) or ip in own:\n                self.event(\'target-denied\');raise PermissionError(\'nonpublic or local\')\n            with socket.socket(af,socket.SOCK_STREAM) as probe:\n                try:probe.bind((str(ip),0))\n                except OSError:pass\n                else:self.event(\'target-denied\');raise PermissionError(\'host address\')\n            if ip.version in FAMILIES[self.exit] and (af,sa) not in out:out.append((af,sa))\n        if not out:self.event(\'exit-family-unavailable\');raise OSError(\'no address\')\n        return out\n    async def connect(self,host,port):\n        # Pin validated numeric sockaddr: no second DNS lookup after policy check.\n        for af,sa in (await self.resolve(host,port))[:8]:\n            s=socket.socket(af,socket.SOCK_STREAM);s.setblocking(False)\n            try:\n                await asyncio.wait_for(asyncio.get_running_loop().sock_connect(s,sa),4)\n                return await asyncio.open_connection(sock=s)\n            except (OSError,TimeoutError):s.close()\n            except BaseException:s.close();raise\n        self.event(\'target-connect-failure\');raise OSError(\'unreachable\')\nasync def write(w,data):\n    w.write(data);await asyncio.wait_for(w.drain(),25)\nasync def duplex(r,w,up,down):\n    async def pipe(a,b):\n        while True:\n            buf=await asyncio.wait_for(a.read(32768),180)\n            if not buf:break\n            await write(b,buf)\n        try:b.write_eof()\n        except (OSError,AttributeError,NotImplementedError,RuntimeError):pass\n    # On half-close keep opposite direction alive; hard deadline and idle timeout.\n    tasks=[asyncio.create_task(pipe(r,down)),asyncio.create_task(pipe(up,w))]\n    try:await asyncio.wait_for(asyncio.gather(*tasks),3600)\n    finally:\n        for task in tasks:task.cancel()\n        await asyncio.gather(*tasks,return_exceptions=True)\n        down.close()\nasync def http_request(r,w,p,peer,on_auth=None):\n    if not p.source_allowed(peer):return\n    raw=await asyncio.wait_for(r.readuntil(b\'\\r\\n\\r\\n\'),8)\n    if len(raw)>8192:raise ValueError(\'overlong\')\n    lines=raw[:-4].decode(\'ascii\').split(\'\\r\\n\'); method,target,version=lines[0].split(\' \')\n    if version not in (\'HTTP/1.0\',\'HTTP/1.1\') or method!=\'CONNECT\':\n        p.event(\'http-unsupported\')\n        await write(w,b\'HTTP/1.1 405 Method Not Allowed\\r\\nConnection: close\\r\\nContent-Length: 0\\r\\n\\r\\n\');return\n    headers={}\n    for line in lines[1:]:\n        key,sep,val=line.partition(\':\')\n        if not sep or not re.fullmatch(\'[A-Za-z0-9-]+\',key) or key.lower() in headers or any(ord(c)<32 and c!=\'\\t\' for c in val):raise ValueError()\n        headers[key.lower()]=val.strip()\n    if \'transfer-encoding\' in headers or headers.get(\'content-length\',\'0\')!=\'0\':raise ValueError()\n    # A missing credential is an ordinary browser challenge, not a guessed password.\n    # It still consumes bounded transport admission capacity and must authenticate before CONNECT.\n    if not headers.get(\'proxy-authorization\'):\n        p.event(\'auth-challenge\')\n        await write(w,b\'HTTP/1.1 407 Proxy Authentication Required\\r\\nProxy-Authenticate: Basic realm="ViaZen"\\r\\nConnection: close\\r\\nContent-Length: 0\\r\\n\\r\\n\');return\n    scheme,_,cred=headers.get(\'proxy-authorization\',\'\').partition(\' \')\n    user=pw=\'\'\n    if scheme.lower()==\'basic\':\n        try:\n            user,sep,pw=base64.b64decode(cred,validate=True).decode(\'ascii\').partition(\':\')\n            if not sep:user=pw=\'\'\n        except (ValueError,UnicodeError,binascii.Error):pass\n    if not p.login(peer,user,pw):\n        await write(w,b\'HTTP/1.1 407 Proxy Authentication Required\\r\\nProxy-Authenticate: Basic realm="ViaZen"\\r\\nConnection: close\\r\\nContent-Length: 0\\r\\n\\r\\n\');return\n    if on_auth:on_auth()\n    host,port=authority(target)\n    try:up,down=await asyncio.wait_for(p.connect(host,port),15)\n    except (OSError,ValueError,TimeoutError):\n        await write(w,b\'HTTP/1.1 403 Forbidden\\r\\nContent-Length: 0\\r\\nConnection: close\\r\\n\\r\\n\');return\n    try:\n        await write(w,b\'HTTP/1.1 200 Connection Established\\r\\n\\r\\n\')\n        await duplex(r,w,up,down)\n    finally:down.close()\nasync def socks_request(r,w,p,peer,on_auth=None):\n    if not p.source_allowed(peer):return\n    async def take(n):return await asyncio.wait_for(r.readexactly(n),6)\n    v,n=await take(2)\n    if v!=5 or not n:raise ValueError()\n    if 2 not in await take(n):await write(w,b\'\\x05\\xff\');return\n    await write(w,b\'\\x05\\x02\')\n    v,n=await take(2)\n    if v!=1 or not n:raise ValueError()\n    user=(await take(n)).decode(\'ascii\');pw=(await take((await take(1))[0])).decode(\'ascii\')\n    if not p.login(peer,user,pw):await write(w,b\'\\x01\\x01\');return\n    if on_auth:on_auth()\n    await write(w,b\'\\x01\\x00\')\n    v,cmd,res,typ=await take(4);suffix=b\'\\x00\\x01\'+b\'\\x00\'*6\n    if (v,cmd,res)!=(5,1,0):await write(w,b\'\\x05\\x07\'+suffix);return\n    if typ==1:host=str(addr(await take(4)))\n    elif typ==4:host=str(addr(await take(16)))\n    elif typ==3:host=(await take((await take(1))[0])).decode(\'ascii\')\n    else:await write(w,b\'\\x05\\x08\'+suffix);return\n    port=int.from_bytes(await take(2),\'big\')\n    try:up,down=await asyncio.wait_for(p.connect(host,port),15)\n    except (OSError,ValueError,TimeoutError):await write(w,b\'\\x05\\x02\'+suffix);return\n    try:\n        await write(w,b\'\\x05\\x00\'+suffix);await duplex(r,w,up,down)\n    finally:down.close()\nasync def accepted_connection(sock,peer,p,ctx,ticket=None):\n    """The socket has already consumed capacity, even before TLS starts."""\n    pending=True\n    transport=None;writer=None\n    def on_auth():\n        nonlocal pending\n        if pending:p.authenticated(peer,ticket);pending=False\n    try:\n        loop=asyncio.get_running_loop()\n        reader=asyncio.StreamReader(limit=8192)\n        proto=asyncio.StreamReaderProtocol(reader)\n        opts={\'ssl\':ctx,\'ssl_handshake_timeout\':HANDSHAKE_TIMEOUT,\'ssl_shutdown_timeout\':2} if ctx else {}\n        transport,_=await asyncio.wait_for(loop.connect_accepted_socket(lambda:proto,sock,**opts),HANDSHAKE_TIMEOUT+1)\n        writer=asyncio.StreamWriter(transport,proto,reader,loop)\n        if p.readiness_peer(peer):return  # TLS certificate readiness only, no CONNECT.\n        await (http_request if ctx else socks_request)(reader,writer,p,peer,on_auth)\n    except (EOFError,TimeoutError,ValueError,asyncio.LimitOverrunError,OSError):\n        p.event(\'tls-handshake-failure\' if transport is None else \'preauth-closed\' if pending else \'active-closed-error\')\n    finally:\n        # Always release capacity, including TLS failure/cancellation.\n        try:\n            if writer is not None:\n                writer.close()\n                try:await asyncio.wait_for(writer.wait_closed(),2)\n                except (OSError,TimeoutError,ValueError):pass\n                finally:transport.abort()\n            elif transport is not None:transport.abort()\n            else:sock.close()\n        finally:p.release(peer,pending,ticket)\nasync def serve_listener(listener,p,ctx):\n    """Accept into a bounded pool rather than letting start_server allocate unbounded SSL state."""\n    tasks=set()\n    loop=asyncio.get_running_loop()\n    accepted=0\n    try:\n        while True:\n            sock,remote=await loop.sock_accept(listener)\n            peer=str(addr(remote[0]))\n            accepted+=1\n            token=object()\n            if not p.reserve(peer,token):\n                sock.close()\n                if accepted%16==0:await asyncio.sleep(0)\n                continue\n            ticket=[False]\n            async def start(s=sock,ip=peer,mark=ticket,token=token):\n                mark[0]=True\n                await accepted_connection(s,ip,p,ctx,token)\n            coroutine=start()\n            try:task=asyncio.create_task(coroutine)\n            except BaseException:\n                coroutine.close();sock.close();p.release(peer,True,token);raise\n            tasks.add(task)\n            def done(t,s=sock,ip=peer,mark=ticket,token=token):\n                tasks.discard(t)\n                if not mark[0]:s.close();p.release(ip,True,token)\n                if not t.cancelled():t.exception()\n            task.add_done_callback(done)\n            if accepted%16==0:await asyncio.sleep(0)\n    finally:\n        listener.close()\n        pending=tuple(tasks)\n        for t in pending:t.cancel()\n        await asyncio.gather(*pending,return_exceptions=True)\nasync def serve(c,credentials):\n    mode=c[\'mode\'];host=c[\'bind\'];port=c[\'port\']\n    if mode==\'socks5\' and host!=\'127.0.0.1\':raise ValueError(\'SOCKS5 must bind loopback\')\n\n    if mode not in (\'https\',\'socks5\'):raise ValueError(\'mode\')\n    p=Policy(c)\n    ctx=None\n    if mode==\'https\':\n        ctx=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER);ctx.minimum_version=ssl.TLSVersion.TLSv1_2\n        ctx.set_alpn_protocols([\'http/1.1\']);ctx.load_cert_chain(credentials/\'cert\',credentials/\'key\')\n    listeners=[];tasks=[]\n    try:\n        # Bind ALL requested sockets before accepting any; never silently degrade dual-stack.\n        for v in FAMILIES[p.entry]:\n            h=host if mode=="socks5" or not "entry_family" in c else ("0.0.0.0" if v==4 else "::")\n            if addr(h).version!=v:raise ValueError("listener/config family mismatch")\n            af=socket.AF_INET if v==4 else socket.AF_INET6\n            sock=socket.socket(af,socket.SOCK_STREAM);listeners.append(sock)\n            if v==6:sock.setsockopt(socket.IPPROTO_IPV6,socket.IPV6_V6ONLY,1)\n            sock.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)\n            sock.setblocking(False);sock.bind((h,port));sock.listen(128 if p.public else 32)\n        tasks=[asyncio.create_task(serve_listener(sock,p,ctx)) for sock in listeners]\n        if p.public:tasks.append(asyncio.create_task(p.report_loop()))\n        await asyncio.gather(*tasks)\n    finally:\n        for task in tasks:task.cancel()\n        if tasks:await asyncio.gather(*tasks,return_exceptions=True)\n        for sock in listeners:sock.close()\nif __name__==\'__main__\':\n    logging.basicConfig(level=logging.INFO,format=\'%(message)s\')\n    root=Path(os.environ[\'CREDENTIALS_DIRECTORY\'])\n    asyncio.run(serve(json.loads((root/\'config\').read_text()),root))\n\n'
# Isolated browser proxy module. BP_RUNTIME is embedded at packaging time.
BP_HOME=Path("/etc/viazen-browser-proxy")
BP_LIB=Path("/usr/local/lib/viazen-browser-proxy")
BP_MARK="# ViaZen managed browser proxy, schema 1"
BP_MODES=("https","ssh","socks5")
def bp_paths(mode):
    if mode not in BP_MODES:raise Stop("未知的代理类型。")
    return BP_HOME/mode, UNITS/("viazen-browser-"+mode+".service")
def bp_dir(path,create=False):
    if create:path.mkdir(mode=0o700,exist_ok=True)
    if path.is_symlink() or not path.is_dir() or path.stat().st_uid!=0 or path.stat().st_mode&0o022:raise Stop("目录权限异常，未修改。")
def bp_unit(mode,c):
    m,u=bp_paths(mode)
    cred=["config"]+({"https":["cert","key"],"ssh":["sshkey"],"socks5":[]}[mode])
    return BP_MARK+"\n[Unit]\nDescription=ViaZen isolated browser proxy "+mode+"\nAfter=network.target\n[Service]\nType=exec\nEnvironment=HOME=/nonexistent\nDynamicUser=yes\nNoNewPrivileges=yes\nProtectSystem=strict\nProtectHome=yes\nPrivateDevices=yes\nPrivateTmp=yes\nProtectKernelTunables=yes\nProtectControlGroups=yes\nRestrictSUIDSGID=yes\nRestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX\nCapabilityBoundingSet=\nUMask=0077\nTasksMax=48\nMemoryMax=128M\nLimitNOFILE=512\nRestart=on-failure\nRestartSec=5\n"+''.join("LoadCredential="+name+":"+str(m/name)+"\n" for name in cred)+"ExecStart=/usr/bin/python3 -I "+str(BP_LIB/"runtime.py")+"\n[Install]\nWantedBy=multi-user.target\n"
def bp_conf(mode):
    d,u=bp_paths(mode);bp_dir(BP_HOME);bp_dir(d)
    if u.is_symlink() or not u.is_file() or not u.read_text().startswith(BP_MARK+"\n"):raise Stop("服务不受本模块管理。")
    cf=d/"config"
    if cf.is_symlink() or cf.stat().st_uid!=0 or cf.stat().st_mode&0o077:raise Stop("配置权限异常。")
    c=json.loads(cf.read_text())
    if c.get("managed")!=BP_MARK or c.get("mode")!=mode:raise Stop("不是该模式的配置。")
    bp_access(c)
    return c
def bp_sys(*args,check=True):
    return subprocess.run(["systemctl",*map(str,args)],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,check=check,timeout=65).returncode
def bp_stop_unit(u):
    bp_sys("stop",u.name,check=False)
    bp_sys("disable",u.name,check=False)
    if bp_sys("is-active","--quiet",u.name,check=False)==0 or bp_sys("is-enabled","--quiet",u.name,check=False)==0:
        raise Stop("未能核实服务已停止并取消开机启动，保留配置便于恢复。")
def bp_clean_empty():
    if BP_HOME.is_dir() and not any(BP_HOME.iterdir()):BP_HOME.rmdir()
    rt=BP_LIB/"runtime.py"
    if (not BP_HOME.exists() and not rt.is_symlink() and rt.is_file() and rt.stat().st_uid==0
            and (rt.read_text()==BP_RUNTIME or hashlib.sha256(rt.read_bytes()).hexdigest()==BP_RUNTIME_LEGACY_SHA)
            and list(BP_LIB.iterdir())==[rt]):
        rt.unlink();BP_LIB.rmdir()
def bp_ssh_security_gate(mode):
    if mode=="ssh":raise Stop("浏览器独立 SSH 暂停：发行版依赖仍有未修复安全公告，等待重新审查。原管理 SSH 不变。")

def bp_start(mode):
    bp_ssh_security_gate(mode)
    d,u=bp_paths(mode);c=bp_conf(mode)
    bp_sys("daemon-reload");bp_sys("enable","--now",u.name)
    import socket as sk,time as tm
    for _ in range(45):
        if bp_sys("is-active","--quiet",u.name,check=False)==0:
            try:
                pid=subprocess.check_output(["systemctl","show","-p","MainPID","--value",u.name],text=True).strip()
                ss=subprocess.check_output(["ss","-H","-ltnp","sport","=",":"+str(c["port"])],text=True)
                if not pid.isdigit() or pid=="0" or f"pid={pid}," not in ss:raise OSError("listener not ready")
                if mode=="https":
                    for v in bp_families(c.get("entry_family","ipv4")):
                        readiness({"host":c["host"],"probe_loopback":"::1" if v==6 else "127.0.0.1"},c["port"],leaf=d/"cert")
                else:
                    with sk.create_connection(("127.0.0.1",c["port"]),timeout=.5):pass
                bp_gate(mode,True)
                return
            except OSError:pass
        tm.sleep(.25)
    raise Stop("本地服务未就绪，请检查服务状态。")
def bp_reserved():
    ports={22,53,80,443,30401,30411}|used_ports()
    state=current()
    ports|=firewall_protected(state,listeners())
    for v in state.get("port_rules",{}).values():
        if isinstance(v,dict):ports.update(v.get("closed",[]));ports.update(v.get("allowed",[]))
    ports.update(state.get("strict_firewall",{}).get("extra_tcp",[]))
    for v in state.get("access",{}).values():
        if isinstance(v,dict) and isinstance(v.get("port"),int):ports.add(v["port"])
    def walk(o):
        if isinstance(o,dict):
            for k,v in o.items():
                if "port" in str(k).lower() and isinstance(v,int):ports.add(v)
                elif isinstance(v,(dict,list)):walk(v)
        elif isinstance(o,list):
            for v in o:walk(v)
    walk(state)
    for m in BP_MODES:
        d,u=bp_paths(m)
        if d.exists():
            c=bp_conf(m);ports.update((c["port"],c["public_port"]))
    return ports
def bp_port(text):
    if not re.fullmatch(r"[1-9][0-9]{0,4}",text) or not 1024<=int(text)<=65535:raise Stop("仅限 1024–65535。")
    return int(text)
def bp_addrs(domain):
    import socket as sk
    try:
        ips={i[4][0] for i in sk.getaddrinfo(domain,None,type=sk.SOCK_STREAM)}
        if not ips or not all(ipaddress.ip_address(i).is_global for i in ips):raise ValueError()
    except (ValueError,OSError):raise Stop("请先配置专用域名的公网解析，未启动服务。")
    if not any(ipaddress.ip_address(i).version==4 for i in ips):raise Stop("当前候选公网入口仅支持 IPv4；请提供专用 A 记录。")
    if any(ipaddress.ip_address(i).version!=4 for i in ips):raise Stop("请使用专用 A-only 域名，避免客户端选择未监听的 IPv6。")
    return sorted(ips)
BP_SOURCE_DENY=("0.0.0.0/8","10.0.0.0/8","100.64.0.0/10","127.0.0.0/8","169.254.0.0/16",
                "172.16.0.0/12","192.0.0.0/24","192.0.2.0/24","192.88.99.0/24","192.168.0.0/16",
                "198.18.0.0/15","198.51.100.0/24","203.0.113.0/24","224.0.0.0/4","240.0.0.0/4")
def bp_allow(text):
    try:n=ipaddress.ip_network(text.strip(),strict=True)
    except (ValueError,AttributeError):raise Stop("请输入使用者的公网 IPv4 或受信 CIDR。")
    if (n.prefixlen<(24 if n.version==4 else 64) or not n.network_address.is_global or not n.broadcast_address.is_global
            or any(n.overlaps(ipaddress.ip_network(x)) for x in (BP_SOURCE_DENY if n.version==4 else BP_V6_DENY))):
        raise Stop("仅接受公网来源：IPv4 至少 /24，IPv6 至少 /64。")
    return str(n)
def bp_detach(mode,c):
    src=c.get("certificate_source","")
    if mode!="https" or not re.fullmatch(r"acme:[a-zA-Z0-9._-]+",src):return
    rec=ACME/"registry"/(src[5:]+".json")
    if not rec.is_file() or rec.is_symlink():return
    item=json.loads(rec.read_text());d,u=bp_paths(mode)
    if item.get("purpose")=="browser-https" and item.get("service")==u.name and item.get("cert")==str(d/"cert"):
        for k in ("cert","key","service","domain","port","probe"):item.pop(k,None)
        atomic(rec,json.dumps(item))
# HTTPS access policy. Legacy configurations are always interpreted as strict.
BP_MAX_SOURCES=12
BP_BLOCK_MARK=BP_MARK+"\nblocked"
BP_RUNTIME_LEGACY_SHA="413da2eaab1d34859fce9d0b8e5a9ba716b7aa9a0e7ab21fbf2f424a0cb12c18"

def bp_allow_set(value,*,optional=False):
    if isinstance(value,str):
        parts=value.split(",") if value.strip() else []
    elif isinstance(value,list) and all(isinstance(item,str) for item in value):
        parts=value
    else:raise Stop("受信来源列表格式错误。")
    if len(parts)>BP_MAX_SOURCES or (not parts and not optional) or any(not item.strip() for item in parts):
        raise Stop("请填写 1 至 12 个受信公网 IP 或 CIDR，逗号分隔。")
    return list(dict.fromkeys(bp_allow(item) for item in parts))

def bp_access(c):
    mode=c.get("mode")
    if mode!="https":
        if "access_mode" in c or "allowed_sources" in c:raise Stop("访问方式仅适用于 HTTPS。")
        if mode=="socks5" and (c.get("allow")!="127.0.0.1/32" or c.get("bind")!="127.0.0.1"):
            raise Stop("SOCKS5 仅允许认证本地回环。")
        return "strict", [c.get("allow","")]
    if ("access_mode" in c)!=("allowed_sources" in c):raise Stop("HTTPS 访问配置不完整。")
    policy=c.get("access_mode","strict")
    if policy not in ("strict","flexible"):raise Stop("未知 HTTPS 访问方式。")
    if "allowed_sources" in c:
        if "access_mode" not in c or not isinstance(c["allowed_sources"],list):raise Stop("HTTPS 访问配置不完整。")
        sources=bp_allow_set(c["allowed_sources"],optional=policy=="flexible")
        if c["allowed_sources"]!=sources or c.get("allow")!=(sources[0] if sources else ""):
            raise Stop("HTTPS 受信来源配置不一致。")
    else:
        if policy!="strict":raise Stop("灵活访问配置不完整。")
        sources=bp_allow_set([c.get("allow","")])
    if any(ipaddress.ip_network(net).version not in bp_families(c.get("entry_family","ipv4")) for net in sources):raise Stop("受信地址与入口地址族不匹配。")
    bp_families(c.get("exit_family","dual"))
    return policy,sources

def bp_access_config(c,policy,sources):
    if c.get("mode")!="https" or policy not in ("strict","flexible"):raise Stop("仅 HTTPS 支持访问方式切换。")
    sources=bp_allow_set(sources,optional=policy=="flexible")
    updated={**c,"access_mode":policy,"allowed_sources":sources,"allow":sources[0] if sources else ""}
    bp_access(updated)
    return updated

def bp_risk_confirm():
    return confirm("灵活模式：取消所选公网地址族的来源限制，只保留真实 TLS 与独立账号密码认证。公网扫描、暴力破解及资源消耗风险增加。是否明确授权此 HTTPS 入口采用灵活模式")

def bp_prompt_https_access():
    choice=menu_choice("HTTPS 访问方式：1 严格（默认，受信公网 IP / CIDR + 账号密码）；2 灵活（公网 + 账号密码）；0 取消",range(3),1)
    if choice=="0":raise Stop("已取消 HTTPS 安装。")
    if choice=="2":
        if not bp_risk_confirm():raise Stop("未确认公网灵活访问风险，未安装。")
        return "flexible",[]
    return "strict",bp_allow_set(ask("浏览器受信公网 IP 或 CIDR（IPv4 至少 /24；IPv6 至少 /64）（逗号分隔，最多 12 项）"))

def bp_runtime_status():
    path=BP_LIB/"runtime.py"
    if not path.exists() and not path.is_symlink():
        if any(d.exists() or d.is_symlink() or u.exists() or u.is_symlink() for d,u in (bp_paths(m) for m in BP_MODES)):
            raise Stop("已登记的独立代理缺少运行引擎；不覆盖未知状态。")
        return "missing",None
    bp_dir(BP_LIB)
    if path.is_symlink() or not path.is_file() or path.stat().st_uid!=0 or path.stat().st_mode&0o022:
        raise Stop("独立运行引擎路径或权限异常。")
    raw=path.read_bytes()
    if raw==BP_RUNTIME.encode():return "current",raw
    if hashlib.sha256(raw).hexdigest()in (BP_RUNTIME_LEGACY_SHA,"3dbd133f678f9aedf56588088d5fdecb80cbd48320b09d5efcd25cbb61b59748","0ee64ff5522c5c95a643bffd05ed6722ecb0fef06e18f86061748653c019d641"):return "legacy",raw
    raise Stop("独立运行引擎版本或来源不一致；未覆盖。")

def bp_gate_is_blocked(mode):
    if mode=="socks5":return False
    d,u=bp_paths(mode);flag=d/"allow-firewall"
    if not flag.exists() and not flag.is_symlink():return False
    if flag.is_symlink() or not flag.is_file() or flag.stat().st_uid!=0:raise Stop("独立 ACL 状态异常。")
    content=flag.read_text()
    if content not in (BP_MARK,BP_BLOCK_MARK):raise Stop("独立 ACL 状态异常。")
    return content==BP_BLOCK_MARK

def bp_stop_fail_closed(mode,u):
    try:bp_stop_unit(u)
    except (Stop,OSError,ValueError,subprocess.SubprocessError):
        if mode=="https":
            try:bp_gate(mode,"blocked")
            except (Stop,OSError,ValueError,subprocess.SubprocessError):raise Stop("严重：旧服务未核实停止、专用入口阻断也未核实，请从可信云防火墙隔离此端口。")
            raise Stop("未核实旧服务停止；专用 HTTPS 入口已阻断。请先核对服务再启用，旧连接终止/凭据撤销未确认。")
        raise
    try:bp_gate(mode,False)
    except (Stop,OSError,ValueError,subprocess.SubprocessError):
        if mode=="https":
            try:bp_gate(mode,"blocked")
            except (Stop,OSError,ValueError,subprocess.SubprocessError):raise Stop("服务已停止，但独立ACL清理及阻断未核实；请勿启用，核对防火墙。")
            raise Stop("服务已停止，独立入口暂时保持阻断；请核对状态。")
        raise

def bp_restore_unit_state(mode,running,enabled):
    d,u=bp_paths(mode)
    if running:bp_start(mode)
    if enabled:
        bp_sys("enable",u.name)
    else:
        bp_sys("disable",u.name)
    if (bp_sys("is-active","--quiet",u.name,check=False)==0)!=running or (bp_sys("is-enabled","--quiet",u.name,check=False)==0)!=enabled:
        raise Stop("独立服务运行或开机状态未能核实。")

def bp_upgrade_runtime(replacement=None):
    status,old=bp_runtime_status()
    allowed_old=("3dbd133f678f9aedf56588088d5fdecb80cbd48320b09d5efcd25cbb61b59748","0ee64ff5522c5c95a643bffd05ed6722ecb0fef06e18f86061748653c019d641")
    if replacement is None:
        if status!="legacy":return False
        replacement=BP_RUNTIME.encode()
        if hashlib.sha256(old).hexdigest() in allowed_old:
            bp_saved_runtime(old,write=True)
    else:
        # Explicit rollback accepts only a locally preserved, verified prior runtime.
        if status!="current" or hashlib.sha256(replacement).hexdigest() not in allowed_old:raise Stop("未知回退引擎，不修改服务。")
        if bp_saved_runtime(replacement,write=False)!=replacement:raise Stop("回退备份校验不一致。")
        if hashlib.sha256(replacement).hexdigest()==allowed_old[0]:
            c=bp_conf("https")
            if c.get("entry_family","ipv4")!="ipv4" or c.get("exit_family","dual")!="dual":raise Stop("dev.5 不支持现在的地址族设置；仅允许回退兼容的 dev.6。")

    path=BP_LIB/"runtime.py";states=[]
    for mode in BP_MODES:
        # dev.5 local-only SOCKS is wire/config compatible. A running process keeps its old code.
        if mode=="socks5" and hashlib.sha256(old).hexdigest() in ("3dbd133f678f9aedf56588088d5fdecb80cbd48320b09d5efcd25cbb61b59748","0ee64ff5522c5c95a643bffd05ed6722ecb0fef06e18f86061748653c019d641",hashlib.sha256(BP_RUNTIME.encode()).hexdigest()):continue
        d,u=bp_paths(mode)
        if not (d.exists() or d.is_symlink() or u.exists() or u.is_symlink()):continue
        bp_ssh_security_gate(mode)
        bp_conf(mode)
        running=bp_sys("is-active","--quiet",u.name,check=False)==0
        if running and bp_gate_is_blocked(mode):raise Stop("独立 HTTPS 入口正在故障阻断状态，请先核对停用再升级。")
        enabled=bp_sys("is-enabled","--quiet",u.name,check=False)==0
        states.append((mode,running,enabled,d,u))
    stopped=[];written=False
    try:
        # Stop only active independent units, keeping old policy and credentials verbatim.
        for mode,running,enabled,d,u in states:
            if running:
                bp_stop_fail_closed(mode,u);stopped.append((mode,running,enabled,d,u))
        written=True;atomic(path,replacement,0o644)
        for mode,running,enabled,d,u in stopped:bp_restore_unit_state(mode,running,enabled)
        print("独立 HTTPS 运行引擎切换并核验完成；配置、证书、端口和认证保留。")
        return True
    except BaseException:
        issues=[]
        if written:
            for mode,running,enabled,d,u in stopped:
                try:bp_stop_fail_closed(mode,u)
                except (Stop,OSError,ValueError,subprocess.SubprocessError):issues.append(mode+" 停用失败")
            try:atomic(path,old,0o644)
            except OSError:issues.append("旧引擎恢复失败")
        if not issues:
            for mode,running,enabled,d,u in stopped:
                try:bp_restore_unit_state(mode,running,enabled)
                except (Stop,OSError,ValueError,subprocess.SubprocessError):issues.append(mode+" 原服务恢复失败")
        if issues:
            for mode,running,enabled,d,u in stopped:
                try:bp_stop_fail_closed(mode,u)
                except (Stop,OSError,ValueError,subprocess.SubprocessError):pass
            raise Stop("独立引擎升级回滚未完全核实，请检查模块状态："+"、".join(issues))
        raise

def bp_reconfigure(mode,new):
    # Credential change/ACL change is a stop/start, not reload. Existing sessions terminate.
    d,u=bp_paths(mode);old=bp_conf(mode);cf=d/"config";before=cf.read_bytes()
    bp_access(new)
    # Legacy runtime ignores new access fields; never write them until the trusted runtime is current.
    status,_=bp_runtime_status()
    if status=="legacy":bp_upgrade_runtime()
    elif status!="current":raise Stop("独立运行引擎未就绪。")
    blocked=bp_gate_is_blocked(mode)
    active_now=bp_sys("is-active","--quiet",u.name,check=False)==0
    running=active_now and not blocked
    enabled=bp_sys("is-enabled","--quiet",u.name,check=False)==0 and not blocked
    stopped=False;written=False
    try:
        if active_now:
            bp_stop_fail_closed(mode,u);stopped=True
        written=True;atomic(cf,json.dumps(new))
        if running:bp_restore_unit_state(mode,running,enabled)
    except BaseException:
        issues=[]
        if written and running:
            try:bp_stop_fail_closed(mode,u)
            except (Stop,OSError,ValueError,subprocess.SubprocessError):issues.append("未核实新服务停止")
        if written:
            try:atomic(cf,before,0o600)
            except OSError:issues.append("旧配置恢复失败")
        if stopped and not issues:
            try:bp_restore_unit_state(mode,running,enabled)
            except (Stop,OSError,ValueError,subprocess.SubprocessError):issues.append("旧服务恢复失败")
        if issues:
            try:bp_stop_fail_closed(mode,u)
            except (Stop,OSError,ValueError,subprocess.SubprocessError):pass
            raise Stop("独立代理调整回滚未完全核实，请检查状态："+"、".join(issues))
        raise

def bp_change_policy(c):
    policy,sources=bp_access(c)
    choice=menu_choice("HTTPS 访问方式：1 切换严格（指定受信来源）；2 切换灵活（所选入口地址族的公网来源）；0 返回",range(3),0)
    if choice=="0":return
    want="strict" if choice=="1" else "flexible"
    if want==policy:
        print("当前已为所选方式，无需切换。")
        return
    if want=="flexible":
        if not bp_risk_confirm():return
    else:
        sources=bp_allow_set(ask("严格模式受信公网 IP / CIDR（与入口地址族一致）（逗号分隔，最多 12 项）",",".join(sources) or None))
        print("严格模式允许来源：","、".join(sources))
        if not confirm("切换严格方式，其他来源将拒绝；仅重启此 HTTPS 服务"):return
    bp_reconfigure("https",bp_access_config(c,want,sources))
    print("HTTPS 访问方式已切换。域名、端口、证书、账号密码、DNS/DDNS 保持原样。")

# Browser DNS is an independent Cloudflare transaction. Never reuse the original DDNS token or updater.
BP_DNS_MARK="# ViaZen managed browser DNS, schema 1"
BP_DNS_ID=re.compile(r"[a-f0-9]{32}")
BP_DNS_TIMER="viazen-browser-ddns.timer"
BP_DNS_SERVICE="viazen-browser-ddns.service"
BP_DNS_WAIT_DELAYS=(0,2,4,8,15,30,30)

class BrowserDnsPending(Stop):
    pass


def bp_dns_pending():
    return BP_HOME/"dns-pending"

def bp_dns_identity(state):
    zone=host(state.get("zone") or "")
    label=state.get("label","")
    if not re.fullmatch(r"[a-z]{2}[0-9]{2}",label):
        raise Stop("不能从现有 ViaZen 部署唯一确认地区和服务器编号，请选手工域名。")
    protect_domain(zone)
    if not state.get("public") or state.get("staged"):
        raise Stop("请先完成核心节点及订阅部署，再启用自动代理 DNS。")
    identity=server_identity(zone)
    if state.get("server_identity") and state["server_identity"]!=identity:
        raise Stop("本机身份与 ViaZen 已登记身份不一致，自动 DNS 停止。")
    name=host(f"proxy-{label}.{zone}")
    protect_domain(name)
    return zone,label,identity,name

def bp_dns_private_json(path):
    raw=private_record(path,limit=16384)
    if not raw:
        raise Stop("独立浏览器 DNS 配置缺失或权限异常。")
    try:
        obj=json.loads(raw)
        if not isinstance(obj,dict):raise ValueError()
        return obj
    except ValueError:
        raise Stop("独立浏览器 DNS 配置异常。") from None

def bp_dns_token(path):
    tok=(private_record(path,limit=2048) or "").strip()
    if not re.fullmatch(r"[A-Za-z0-9_-]{25,120}",tok):
        raise Stop("独立代理 Cloudflare 凭据不可用；请核对授权。")
    return tok

def bp_dns_meta_valid(meta):
    if isinstance(meta,dict) and meta.get("schema")==2:return bp_set_validate(meta)
    if isinstance(meta,dict):bp_families(meta.get("exit_family","dual"))
    try:
        zone=host(meta["zone"]);label=meta["label"];name=host(meta["domain"])
        protect_domain(zone);protect_domain(name)
        if (meta["schema"]!=1 or not re.fullmatch(r"[a-z]{2}[0-9]{2}",label) or
            name!=f"proxy-{label}.{zone}" or not BP_DNS_ID.fullmatch(meta["zone_id"]) or
            not re.fullmatch(r"[a-f0-9]{24}",meta["identity"]) or
            type(meta["owned"]) is not bool or type(meta["dynamic"]) is not bool or
            type(meta.get("await_local",False)) is not bool or
            (meta.get("await_local") and (not meta["owned"] or not meta.get("record_id")))):
            raise ValueError()
        valid_ip(meta["ip"],4)
        bp_port(str(meta["port"]));bp_port(str(meta["public_port"]))
        if meta.get("pending_ip"):valid_ip(meta["pending_ip"],4)
        if meta.get("record_id") and not BP_DNS_ID.fullmatch(meta["record_id"]):raise ValueError()
        if meta["owned"]:
            if not re.fullmatch(r"ViaZen browser "+re.escape(label)+r" \| host:"+meta["identity"]+r" \| txn:[a-f0-9]{24}",meta["marker"]):raise ValueError()
        elif meta["marker"] or meta["dynamic"] or not meta.get("record_id"):raise ValueError()
        if meta["dynamic"]:
            source=host(meta["source"]);protect_domain(source)
            if source==name or not source.endswith("."+zone) or not BP_DNS_ID.fullmatch(meta["source_id"]):raise ValueError()
        return meta
    except (KeyError,ValueError,TypeError,Stop):
        raise Stop("独立浏览器 DNS 配置或归属记录不可信，未修改。") from None

def bp_dns_route(meta,token):
    route=cf_route(meta["zone"],token)
    if route!="zones/"+meta["zone_id"]+"/dns_records":
        raise Stop("独立代理 Cloudflare 区域身份变化，未修改。")
    return route

def bp_dns_rows(token,route,name):
    rows=cloudflare(token,"GET",route+"?"+urllib.parse.urlencode({"name":name,"per_page":100}))
    if (not isinstance(rows,list) or len(rows)>=100 or
            any(not isinstance(r,dict) or r.get("name")!=name or not BP_DNS_ID.fullmatch(r.get("id","")) for r in rows)):
        raise Stop("无法唯一完整核对指定代理域名的 DNS 记录。")
    return rows

def bp_dns_matches(row,meta,ip,*,ownership=False):
    wanted={"type":"A","name":meta["domain"],"content":ip,"proxied":False}
    return isinstance(row,dict) and record_matches(row,wanted) and (not ownership or
            row.get("id")==meta.get("record_id") and row.get("comment")==meta["marker"] and row.get("ttl")==120)

def bp_dns_static_ip(state):
    # Only a confirmed, locally bound global IPv4 may be autodetected as an ordinary direct endpoint.
    expected=valid_ip(state["address"],4)
    raw=json.loads(output(["ip","-j","-4","address","show","scope","global"]))
    local={str(ipaddress.ip_address(a["local"])) for i in raw for a in i.get("addr_info",[])
           if a.get("family")=="inet" and a.get("local")}
    if expected not in local or detect_public_ipv4()!=expected:
        raise Stop("本机已登记公网 IPv4、接口或实际公网探测不一致；请使用手工域名，或先核实可信 NAT DDNS。")
    return expected

def bp_dns_source_cfg(zone,zone_id):
    # The existing updater and its credentials are strictly read-only here.
    cfg=bp_dns_private_json(ddns_conf_path())
    if (cfg.get("zone")!=zone or cfg.get("zone_id")!=zone_id or not active("viazen-ddns.timer")
            or type(cfg.get("last_checked")) is not int or not 0<=int(time.time())-cfg["last_checked"]<=7200):
        raise Stop("现有 IPv4 DDNS 未启用、区域不匹配或同步过期；请先独立核实原 DDNS，不自动改它。")
    valid_ip(cfg.get("last_ip",""),4)
    if not isinstance(cfg.get("hosts"),list) or not cfg["hosts"]:raise Stop("没有可信已登记 A-only DDNS 来源。")
    return cfg

def bp_dns_source_value(meta,token,*,first=False):
    cfg=bp_dns_source_cfg(meta["zone"],meta["zone_id"])
    name=host(meta["source"])
    protect_domain(name)
    if name==meta["domain"] or name not in cfg["hosts"] or not name.endswith("."+meta["zone"]):
        raise Stop("已授权的 DDNS 来源不再匹配现有配置，未修改任何 DNS。")
    route=bp_dns_route(meta,token)
    ip=valid_ip(cfg["last_ip"],4)
    rows=bp_dns_rows(token,route,name)
    if (len(rows)!=1 or rows[0].get("type")!="A" or rows[0].get("proxied") is not False or
            rows[0].get("content")!=ip or (not first and rows[0]["id"]!=meta["source_id"])):
        raise Stop("已授权的来源不再是唯一且已同步的灰云 A 记录，拒绝自动更新。")
    if dns_addresses(name)!={ip}:
        raise Stop("可信来源 A 解析尚未与原 DDNS 同步；待 TTL 更新后重试。")
    return ip,rows[0]["id"]

def bp_dns_plan(state,token,local_port,public_port):
    zone,label,identity,name=bp_dns_identity(state)
    route=cf_route(zone,token)
    zid=route.split("/")[1]
    raw=ip_identity(state.get("address",""))
    nat=bool((state.get("nat_ipv4") or {}).get("enabled") or state.get("fed_nat") or raw and raw.version==6)
    meta={"schema":1,"zone":zone,"zone_id":zid,"label":label,"identity":identity,"domain":name,
          "dynamic":nat,"owned":True,"record_id":"","marker":f"ViaZen browser {label} | host:{identity} | txn:{secrets.token_hex(12)}",
          "ip":"","pending_ip":"","port":local_port,"public_port":public_port}
    if nat:
        cfg=bp_dns_source_cfg(zone,zid)
        candidates=sorted({host(h) for h in cfg["hosts"] if isinstance(h,str) and h.endswith("."+zone) and h!=name})
        fed=state.get("fed_nat") or {}
        preferred=fed.get("domain") if fed.get("domain") in candidates else candidates[0] if len(candidates)==1 else ""
        if not candidates:raise Stop("未找到已启用的独立可信 A-only DDNS 来源。")
        print("以下为原 DDNS 已登记来源，仅查询，不修改：","、".join(candidates))
        source=host(ask("确认实际服务商共享 IPv4 入站与独立映射所对应的现有 DDNS 来源",preferred or None))
        if source not in candidates:raise Stop("来源未获确认，不创建代理 DNS。")
        meta["source"]=source
        meta["ip"],meta["source_id"]=bp_dns_source_value(meta,token,first=True)
        print("NAT 计划：只读跟随",source,"公网 IPv4",meta["ip"],"公网 TCP",public_port,"→ 本机 TCP",local_port)
        if not confirm("已在服务商后台确认这个实际共享 IPv4 入站和独立端口映射，且不与 SSH、节点、联邦冲突"):
            raise Stop("NAT 映射未确认；未修改 DNS 或服务。")
    else:
        meta["ip"]=bp_dns_static_ip(state)
    rows=bp_dns_rows(token,route,name)
    if rows:
        if len(rows)!=1 or not bp_dns_matches(rows[0],meta,meta["ip"]):
            raise Stop("代理专用域名已有冲突、重复或非灰云单 A 记录；绝不覆盖。")
        if nat:
            raise Stop("该 NAT 代理 A 记录已存在，不能在未知归属上开启自动动态更新。请保留现有记录并选择手工模式，或先按独立授权核实。")
        meta.update(owned=False,record_id=rows[0]["id"],marker="")
        print("匹配现有唯一灰云 A，复用但不认领或删除。")
    else:
        print("计划新增专用灰云 A：",name,"→",meta["ip"],"（原有 DNS 不变）。")
    return bp_dns_meta_valid(meta)

def bp_dns_pending_save(meta):
    atomic(bp_dns_pending()/"journal.json",json.dumps(meta),0o600)

def bp_dns_pending_clear():
    p=bp_dns_pending()
    if not p.exists() and not p.is_symlink():return
    bp_dir(p)
    if any(x.is_symlink() or x.name not in {"journal.json","token"} or not x.is_file() for x in p.iterdir()):
        raise Stop("待处理 DNS 目录含未知内容，未删除。")
    for name in ("journal.json","token"):(p/name).unlink(missing_ok=True)
    p.rmdir()

def bp_dns_assert_exact(meta,token):
    if meta.get("schema")==2:
        bp_set_verify(meta,token);bp_set_still_current(current(),meta,token);return
    # Recheck exact Cloudflare authoritative zone, record ID and transaction ownership.
    route=bp_dns_route(meta,token)
    rows=bp_dns_rows(token,route,meta["domain"])
    if len(rows)!=1 or rows[0]["id"]!=meta["record_id"] or not bp_dns_matches(rows[0],meta,meta["ip"],ownership=meta["owned"]):
        raise Stop("代理专用 DNS 记录已改变、冲突或归属不能确认；不启动服务。")
    actual=cloudflare(token,"GET",route+"/"+meta["record_id"])
    if not bp_dns_matches(actual,meta,meta["ip"],ownership=meta["owned"]) or actual.get("id")!=meta["record_id"]:
        raise Stop("代理专用 DNS 记录回读不一致；不启动服务。")
    if meta["dynamic"]:
        ip,rid=bp_dns_source_value(meta,token)
        if ip!=meta["ip"] or rid!=meta["source_id"]:
            raise Stop("等待过程中 NAT/DDNS 来源已改变；不可启动旧地址。")

def bp_dns_local_snapshot(domain):
    # Match the actual proxy libc lookup, not getent AI_ADDRCONFIG filtering. A child process bounds NSS stalls.
    code="""import socket,sys,json
try:
    out=sorted({i[4][0] for i in socket.getaddrinfo(sys.argv[1],None,type=socket.SOCK_STREAM)})
    print(json.dumps(['ok',out]))
except socket.gaierror as e:
    print(json.dumps(['missing' if e.errno in {socket.EAI_NONAME,getattr(socket,'EAI_NODATA',socket.EAI_NONAME)} else 'unavailable',[]]))
except OSError:
    print(json.dumps(['unavailable',[]]))
"""
    try:
        r=subprocess.run([sys.executable,"-c",code,domain],capture_output=True,text=True,timeout=4,check=True)
        status,values=json.loads(r.stdout)
        if status not in ("ok","missing","unavailable") or not isinstance(values,list):raise ValueError()
        ips={str(ipaddress.ip_address(x)) for x in values}
        if (status!="ok" and ips) or (status=="ok" and not ips):raise ValueError()
        return status,ips
    except (OSError,ValueError,TypeError,subprocess.SubprocessError):
        return "unavailable",set()

def bp_dns_public_exact(domain,ip):
    # Unlike generic DNS matching, require direct A at this name and NODATA for AAAA from BOTH recursive resolvers.
    # A CNAME chain, even one ending at the expected address, is not an A-only contract.
    expected={valid_ip(ip,4)}
    results=[]
    for resolver in PUBLIC_DNS_RESOLVERS:
        answer_ok=True
        for kind in (1,28):
            try:
                data=dns_response(resolver,domain,kind)
            except (Stop,OSError,ValueError,TypeError,KeyError,AttributeError):
                answer_ok=False;continue
            if not isinstance(data,dict) or data.get("Status") not in (0,3) or data.get("TC"):
                answer_ok=False;continue
            rows=data.get("Answer",[])
            if not isinstance(rows,list):
                answer_ok=False;continue
            vals=set()
            for row in rows:
                if not isinstance(row,dict):
                    raise Stop("公共 DNS 应答异常，不启动代理。")
                typ=row.get("type")
                if typ==5 or typ in (1,28) and (typ!=kind or str(row.get("name","")).lower().rstrip(".")!=domain):
                    raise Stop("公共 DNS 存在 CNAME 或不匹配的直连地址类型；不启动代理。")
                if typ!=kind:
                    raise Stop("公共 DNS 含不符合专用 A-only 的应答；不启动代理。")
                try:a=ipaddress.ip_address(row["data"])
                except (KeyError,TypeError,ValueError):raise Stop("公共 DNS 地址异常；不启动代理。") from None
                if a.version!=(4 if kind==1 else 6):raise Stop("公共 DNS 地址类型异常；不启动代理。")
                vals.add(str(a))
            if kind==28 and vals or kind==1 and vals and vals!=expected:
                raise Stop("公共 DNS 有错误 A 或 AAAA；不启动代理。")
            if data["Status"]!=0 or kind==1 and vals!=expected:
                answer_ok=False
        results.append(answer_ok)
    return len(results)==2 and all(results)

def bp_dns_wait_aonly(meta,token):
    domain=meta["domain"];expected={meta["ip"]}
    # Local wait intervals are bounded to 89 seconds plus each bounded DNS lookup.
    # Query public recursors at the start/middle/end, and recheck just before success
    # (not every local retry), preventing an immediate contradictory local failure.
    waits=BP_DNS_WAIT_DELAYS
    public=False;unavailable=False
    for index,delay in enumerate(waits):
        if delay:time.sleep(delay)
        status,ips=bp_dns_local_snapshot(domain)
        unavailable |= status=="unavailable"
        if ips and ips!=expected:
            raise Stop("代理专用域名本机解析返回错误 A 或 AAAA；不启动服务。")
        checked=index in (0,3,len(waits)-1)
        if checked:
            public=bp_dns_public_exact(domain,meta["ip"])
        if status=="ok" and ips==expected and public:
            if not checked:public=bp_dns_public_exact(domain,meta["ip"])
            if public:
                bp_dns_assert_exact(meta,token)
                print("代理专用 A 记录归属、两个公共 DNS 和本机 A-only 解析均一致。")
                return
        if index<len(waits)-1:
            print(domain,"等待本机与两个公共 DNS 一致；下一次复查约",waits[index+1],"秒。",flush=True)
    if status in ("ok","missing") and not unavailable and (not ips or ips==expected) and meta["owned"] and (public or bp_family_public_status(domain,expected)=="pending") and meta.get("record_id"):
        # Only a newly created transaction, with its exact authenticated current record,
        # may be preserved. Do not preserve a conflict, resolver timeout or partial response.
        bp_dns_assert_exact(meta,token)
        print("Cloudflare 已核实当前专用记录与归属；两个公共 DNS", "一致" if public else "尚未全部一致","；本机",status)
        if confirm("仅保留本次已核实归属的专用 DNS，等待缓存更新（不签发证书、不启动代理、不开端口）"):
            # Confirmation may take time; do not retain a record changed while the prompt was open.
            bp_dns_assert_exact(meta,token)
            # A negative/absent recursive answer is not a conflicting record.
            # Wrong IP, CNAME or wrong family remains a hard failure.
            if not bp_dns_public_exact(domain,meta["ip"]) and bp_family_public_status(domain,expected)!="pending":raise Stop("公共 DNS 不可验证，不进入等待。")
            after_status,after_ips=bp_dns_local_snapshot(domain)
            if after_status not in ("missing","ok") or (after_status=="missing" and after_ips) or (after_status=="ok" and after_ips!=expected):
                raise Stop("确认后本机 DNS 已改变或无法核实；不保留等待事务。")
            bp_dns_assert_exact(meta,token)
            meta["await_local"]=True
            bp_dns_pending_save(meta)
            raise BrowserDnsPending("已安全保留本次独立 DNS 待处理事务；稍后从 14 → 1 → 8 → 3 续接安装。也可用 8 → 1 核对撤回。未启动服务。")
    raise Stop("代理专用 A-only 解析尚未一致；未启动服务，已核对的本次事务按原规则撤回。")

def bp_dns_resume_context(state,meta,token):
    if meta.get("schema")==2:
        if not meta.get("await_local"):raise Stop("不是可续接的等待事务。")
        bp_set_verify(meta,token);bp_set_still_current(state,meta,token,confirm_mapping=True);return
    # Already authorized pending data is root-only and bound to exactly this host and transaction.
    zone,label,identity,name=bp_dns_identity(state)
    if not meta.get("await_local") or not meta["owned"] or not meta.get("record_id") or (zone,label,identity,name)!=(meta["zone"],meta["label"],meta["identity"],meta["domain"]):
        raise Stop("没有可续接的归属明确 DNS 等待事务；请从菜单 8 核对。")
    raw=ip_identity(state.get("address",""))
    nat=bool((state.get("nat_ipv4") or {}).get("enabled") or state.get("fed_nat") or raw and raw.version==6)
    if nat!=meta["dynamic"]:
        raise Stop("部署地址模式已改变；不可续接旧 DNS 事务。请核对撤回。")
    if nat:
        ip,rid=bp_dns_source_value(meta,token)
        if ip!=meta["ip"] or rid!=meta["source_id"]:
            raise Stop("原已确认 NAT/DDNS 来源已改变；不可续接旧地址。请核对撤回。")
        print("继续 NAT 计划：只读跟随",meta["source"],"公网 IPv4",ip,"公网 TCP",meta["public_port"],"→ 本机 TCP",meta["port"])
        if not confirm("再次确认实际共享 IPv4 入站和上述独立端口映射仍有效且不冲突"):
            raise Stop("NAT 映射未重新确认；不启动服务。")
    elif bp_dns_static_ip(state)!=meta["ip"]:
        raise Stop("已登记公网 IPv4 改变；不可续接旧 DNS 事务。请核对撤回。")
    bp_dns_assert_exact(meta,token)

def bp_dns_prepare(meta,token,*,resume=False):
    if meta.get("schema")==2:return bp_set_prepare(meta,token,resume)
    # Journal before POST, including random comment, so a lost POST response can be reconciled.
    bp_dir(BP_HOME,True)
    p=bp_dns_pending()
    if resume:
        bp_dir(p)
        saved=bp_dns_meta_valid(bp_dns_private_json(p/"journal.json"))
        if not saved.get("await_local") or saved!=meta or bp_dns_token(p/"token")!=token:
            raise Stop("续接 DNS 事务身份或凭据发生变化；不启动服务。")
        bp_dns_assert_exact(meta,token)
    else:
        if p.exists() or p.is_symlink():raise Stop("先用菜单 14 → 1 → 8 检查上次待处理 DNS。")
        p.mkdir(mode=0o700);bp_dns_pending_save(meta);atomic(p/"token",token+"\n",0o600)
        route=bp_dns_route(meta,token)
        rows=bp_dns_rows(token,route,meta["domain"])
        if meta["owned"]:
            if rows:raise Stop("确认后代理 DNS 出现并发记录，未覆盖。")
            wanted={"type":"A","name":meta["domain"],"content":meta["ip"],"ttl":120,"proxied":False,"comment":meta["marker"]}
            made=cloudflare(token,"POST",route,wanted)
            rid=made.get("id","") if isinstance(made,dict) else ""
            if not BP_DNS_ID.fullmatch(rid):raise Stop("未收到可核对的新增 DNS 编号；保留事务以便核查。")
            meta["record_id"]=rid;bp_dns_pending_save(meta)
        bp_dns_assert_exact(meta,token)
    bp_dns_wait_aonly(meta,token)
    # A completed DNS gate is no longer an eligible waiting-only transaction.
    if meta.pop("await_local",False):bp_dns_pending_save(meta)


def bp_dns_delete_owned(meta,token):
    if meta.get("schema")==2:return bp_set_delete(meta,token)
    # Only delete the exact current owned record, even after a lost POST reply.
    if not meta["owned"]:return "reused"
    route=bp_dns_route(meta,token)
    rows=bp_dns_rows(token,route,meta["domain"])
    match=[r for r in rows if r.get("comment")==meta["marker"]]
    if not match:
        if meta.get("record_id") and any(r["id"]==meta["record_id"] for r in rows):return "changed"
        return "absent"
    if len(match)!=1:return "changed"
    row=match[0]
    if meta.get("record_id") and row["id"]!=meta["record_id"]:return "changed"
    check={**meta,"record_id":row["id"]}
    ips={meta["ip"],meta.get("pending_ip")} - {None,""}
    if not any(bp_dns_matches(row,check,ip,ownership=True) for ip in ips):return "changed"
    actual=cloudflare(token,"GET",route+"/"+row["id"],missing_ok=True)
    if actual is None:return "absent"
    if not any(bp_dns_matches(actual,check,ip,ownership=True) for ip in ips):return "changed"
    cloudflare(token,"DELETE",route+"/"+row["id"])
    if any(r["id"]==row["id"] for r in bp_dns_rows(token,route,meta["domain"])):
        raise Stop("删除本次专用 DNS 记录后回读未核实，请人工检查。")
    return "deleted"

def bp_dns_rollback(expected=None):
    p=bp_dns_pending()
    if not p.exists() and not p.is_symlink():return
    try:
        bp_dir(p)
        meta=bp_dns_meta_valid(bp_dns_private_json(p/"journal.json"))
        if expected is not None and any(meta.get(k)!=expected.get(k) for k in ("zone","domain","identity","owned","marker")):
            print("待处理 DNS 与本次事务不一致，拒绝撤回未知事务。")
            return
        result=bp_dns_delete_owned(meta,bp_dns_token(p/"token")) if meta["owned"] else "reused"
        if result=="changed":
            print("待处理 DNS 已被外部变更，拒绝删除；事务保留，人工核对。")
            return
        bp_dns_pending_clear()
        print("独立 DNS 事务已核对撤回；既有或复用记录未改动。")
    except (Stop,OSError,ValueError,KeyError):
        print("独立 DNS 未能核实撤回，事务保留，请用菜单 14 → 1 → 8 重试安全核对；不要删除未知记录。")

def bp_dns_pending_recover():
    p=bp_dns_pending()
    if not p.exists() and not p.is_symlink():print("没有待处理的独立 DNS 事务。");return
    d,u=bp_paths("https")
    if d.exists() or u.exists():
        raise Stop("本机存在 HTTPS 独立代理配置，请先检查状态、停用并移除；如发现未知残留联系人工核对，不覆盖。")
    choice=menu_choice("待处理 DNS：1 安全核对并撤回本次新建记录；2 只清除本地待处理凭据（保留所有 DNS，需自行核对）；3 续接等待本机 DNS 的已授权安装；0 返回",range(4),0)
    if choice=="1" and confirm("核对并仅撤回上次自动新建且归属/目标仍一致的专用 A 记录"):
        bp_dns_rollback()
        bp_clean_empty()
    elif choice=="2" and confirm("未核实远端记录；仅清除本机独立 DNS 待处理凭据，不删除任何 DNS"):
        bp_dns_pending_clear()
        bp_clean_empty()
        print("本地待处理凭据已清除，Cloudflare 记录未更改；重新安装前请人工核对。")
    elif choice=="3":
        meta=bp_dns_meta_valid(bp_dns_private_json(p/"journal.json"))
        if not meta.get("await_local"):raise Stop("不是可续接的本机 DNS 等待事务；请选 1 核对撤回，或选 2 后人工核对。")
        if confirm("继续此前已授权的专用 DNS 记录安装（重新核对归属、访问方式、端口和公共及本机 DNS）"):
            bp_install("https",dns_choice="1",resume=True)

def bp_dns_store(meta,d):
    if meta["owned"]:atomic(d/"dns-token",bp_dns_token(bp_dns_pending()/"token")+"\n",0o600)
    atomic(d/"dns.json",json.dumps(meta),0o600)

def bp_dns_meta(mode):
    d,u=bp_paths(mode)
    p=d/"dns.json"
    if mode!="https" or not p.exists() and not p.is_symlink():return None
    meta=bp_dns_meta_valid(bp_dns_private_json(p))
    c=bp_conf(mode)
    if meta.get("entry_family","ipv4")!=c.get("entry_family","ipv4") or meta["domain"]!=c["host"] or meta.get("port")!=c["port"] or meta.get("public_port")!=c["public_port"] or not meta.get("record_id"):
        raise Stop("代理 DNS 与独立服务配置不一致，未修改。")
    return meta

def bp_dns_timer_units():
    return {UNITS/BP_DNS_SERVICE:BP_DNS_MARK+"\n[Unit]\nDescription=ViaZen independent browser IPv4 DNS follow-up\nAfter=network-online.target\nWants=network-online.target\n[Service]\nType=oneshot\nExecStart=/usr/bin/env bash "+str(SCRIPT)+" browser-ddns-sync\n",
            UNITS/BP_DNS_TIMER:BP_DNS_MARK+"\n[Unit]\nDescription=ViaZen independent browser IPv4 DNS follow-up timer\n[Timer]\nOnBootSec=2min\nOnUnitActiveSec=5min\nRandomizedDelaySec=20s\nPersistent=true\n[Install]\nWantedBy=timers.target\n"}

def bp_dns_timer_check():
    units=bp_dns_timer_units()
    for path,desired in units.items():
        if path.exists() or path.is_symlink():
            if path.is_symlink() or not path.is_file() or path.read_text()!=desired:
                raise Stop("独立浏览器 DNS 定时任务名称冲突，未覆盖。")
    return units

def bp_dns_timer(on,*,remove=False):
    units=bp_dns_timer_check()
    if on:
        for p,v in units.items():
            if not p.exists():atomic(p,v,0o644)
        bp_sys("daemon-reload");bp_sys("enable","--now",BP_DNS_TIMER)
        if bp_sys("is-active","--quiet",BP_DNS_TIMER,check=False)!=0:raise Stop("独立浏览器 DNS 定时任务未启动。")
    else:
        if not any(p.exists() for p in units):return
        bp_sys("disable","--now",BP_DNS_TIMER,check=False);bp_sys("stop",BP_DNS_SERVICE,check=False)
        if bp_sys("is-active","--quiet",BP_DNS_TIMER,check=False)==0 or bp_sys("is-enabled","--quiet",BP_DNS_TIMER,check=False)==0 or bp_sys("is-active","--quiet",BP_DNS_SERVICE,check=False)==0:
            raise Stop("独立 DNS 定时任务未核实停用，保留配置。")
        if remove:
            for p in units:p.unlink(missing_ok=True)
            bp_sys("daemon-reload")

def bp_dns_save_runtime_deny(new_ip,old_ip):
    d,u=bp_paths("https");c=bp_conf("https");old=dict(c)
    prior=list(c.get("deny_addresses",[]))
    values=list(dict.fromkeys([new_ip,old_ip,*prior]))[:16]
    if set(values)==set(prior):return
    c["deny_addresses"]=values
    running=bp_sys("is-active","--quiet",u.name,check=False)==0
    try:
        atomic(d/"config",json.dumps(c))
        if running:
            bp_sys("restart",u.name)
            bp_start("https")
    except BaseException:
        atomic(d/"config",json.dumps(old))
        if running:bp_sys("restart",u.name);bp_start("https")
        raise

def bp_dns_sync(*,allow_stopped=False):
    meta=bp_dns_meta("https")
    if not meta or not meta["dynamic"]:return "not-dynamic"
    d,u=bp_paths("https")
    if not allow_stopped and bp_gate_is_blocked("https"):return "blocked"
    if not allow_stopped and bp_sys("is-active","--quiet",u.name,check=False)!=0:return "stopped"
    token=bp_dns_token(d/"dns-token")
    if meta.get("schema")==2:return bp_set_sync(meta,token,d)
    ip,_=bp_dns_source_value(meta,token)
    route=bp_dns_route(meta,token)
    rows=bp_dns_rows(token,route,meta["domain"])
    if len(rows)!=1:raise Stop("代理 DDNS 不再是唯一灰云 A，拒绝更新。")
    row=rows[0]
    if meta.get("pending_ip") and bp_dns_matches(row,meta,meta["pending_ip"],ownership=True):
        meta["ip"]=meta["pending_ip"];meta["pending_ip"]="";atomic(d/"dns.json",json.dumps(meta))
    elif not bp_dns_matches(row,meta,meta["ip"],ownership=True):
        raise Stop("代理 DDNS 归属、旧 IPv4 或代理状态被外部修改，拒绝更新。")
    if ip==meta["ip"]:
        if meta.get("pending_ip"):meta["pending_ip"]="";atomic(d/"dns.json",json.dumps(meta))
        return "unchanged"
    bp_dns_save_runtime_deny(ip,meta["ip"])
    # Only patch content of the pinned, owned record. Persist intended value before the network write.
    meta["pending_ip"]=ip;atomic(d/"dns.json",json.dumps(meta))
    actual=cloudflare(token,"GET",route+"/"+meta["record_id"])
    if not bp_dns_matches(actual,meta,meta["ip"],ownership=True):
        raise Stop("代理 DDNS 写入前回读发现变更，未更新。")
    cloudflare(token,"PATCH",route+"/"+meta["record_id"],{"content":ip})
    rows=bp_dns_rows(token,route,meta["domain"])
    if len(rows)!=1 or not bp_dns_matches(rows[0],meta,ip,ownership=True):
        raise Stop("代理 DDNS 写入后回读未核实；保留待确认值，下次安全核对。")
    meta["ip"]=ip;meta["pending_ip"]="";atomic(d/"dns.json",json.dumps(meta))
    return "updated"

def bp_dns_remove_record(meta,d):
    if not meta or not meta["owned"]:return
    if not confirm("同时核对并删除由本模块新建且归属/IPv4仍一致的专用 A 记录（回车保留 DNS）"):return
    try:
        result=bp_dns_delete_owned(meta,bp_dns_token(d/"dns-token"))
        if result=="changed":print("专用 DNS 已变更，未删除；请人工核对。")
        else:print("专用 DNS 清理核对完成。")
    except (Stop,OSError,ValueError):
        print("无法核实专用 DNS 删除，记录保留供人工核对；未影响原有 DNS。")

# Schema 2: IPv6 or dual-stack managed record set; schema 1 IPv4 and original DDNS stay compatible.
def bp_set_validate(meta):
    try:
        zone=host(meta["zone"]);label=meta["label"];domain=host(meta["domain"]);identity=meta["identity"]
        protect_domain(zone);protect_domain(domain)
        if (meta["schema"]!=2 or not re.fullmatch(r"[a-z]{2}[0-9]{2}",label) or domain!="proxy-"+label+"."+zone
            or not BP_DNS_ID.fullmatch(meta["zone_id"]) or not re.fullmatch(r"[a-f0-9]{24}",identity)
            or type(meta["dynamic"])!=bool or type(meta["owned"])!=bool or type(meta.get("await_local",False))!=bool
            or not re.fullmatch(r"ViaZen browser "+label+r" \| host:"+identity+r" \| txn:[a-f0-9]{24}",meta["marker"])):raise ValueError()
        entry=meta["entry_family"];bp_families(meta["exit_family"])
        if entry not in ("ipv6","dual"):raise ValueError()
        want=["AAAA"] if entry=="ipv6" else ["A","AAAA"]
        recs=meta["records"]
        if not isinstance(recs,list) or [r["type"] for r in recs]!=want:raise ValueError()
        ids=[]
        for r in recs:
            valid_ip(r["ip"],4 if r["type"]=="A" else 6)
            if type(r["owned"])!=bool or (not r["owned"] or r["id"]) and not BP_DNS_ID.fullmatch(r["id"]):raise ValueError()
            if r["id"]:ids.append(r["id"])
        if (len(ids)!=len(set(ids)) or meta["owned"]!=any(r["owned"] for r in recs) or
            meta["ip"]!=recs[0]["ip"] or meta["record_id"]!=recs[0]["id"] or meta.get("await_local") and (not meta["owned"] or len(ids)!=len(recs))):raise ValueError()
        bp_port(str(meta["port"]));bp_port(str(meta["public_port"]))
        if meta["public_port"]!=meta["port"]:raise ValueError()
        if meta["dynamic"]:
            if entry!="dual" or not recs[0]["owned"] or host(meta["source"])==domain or not meta["source"].endswith("."+zone) or not BP_DNS_ID.fullmatch(meta["source_id"]):raise ValueError()
            if meta.get("pending_ip"):valid_ip(meta["pending_ip"],4)
        return meta
    except (ValueError,TypeError,KeyError,AttributeError,Stop):raise Stop("IPv6/双栈独立 DNS 记录集不可信，未修改。") from None

def bp_set_matches(row,m,r,*,match_pending=False):
    ips=[r["ip"]]
    if match_pending and r["type"]=="A" and m.get("pending_ip"):ips.append(m["pending_ip"])
    if (not isinstance(row,dict) or row.get("name")!=m["domain"] or row.get("type")!=r["type"]
            or row.get("proxied") is not False or row.get("content") not in ips):return False
    if r["id"] and row.get("id")!=r["id"]:return False
    return not r["owned"] or (row.get("comment")==m["marker"]+" | "+r["type"] and row.get("ttl")==120)

def bp_set_verify(m,token,*,partial=False,match_pending=False):
    bp_set_validate(m);route=bp_dns_route(m,token);rows=bp_dns_rows(token,route,m["domain"])
    kinds={r["type"]:r for r in m["records"]};out={}
    for row in rows:
        k=row.get("type")
        if k not in kinds or k in out or not bp_set_matches(row,m,kinds[k],match_pending=match_pending):
            raise Stop("专用 DNS 出现未知、重复或已变更记录，不写入。")
        checked=cloudflare(token,"GET",route+"/"+row["id"])
        if not bp_set_matches(checked,m,kinds[k],match_pending=match_pending) or checked.get("id")!=row["id"]:raise Stop("专用 DNS 按 ID 回读不符。")
        out[k]=checked
    for k,r in kinds.items():
        if k not in out and (not partial or not r["owned"]):raise Stop("已授权的专用 DNS 记录缺失。")
    return out

def bp_set_plan(state,token,port,ext,entry,exitmode):
    if port!=ext:raise Stop("IPv6/双栈公网域名需要相同内外端口；NAT 不同端口请使用独立 IPv4 入口。")
    zone,label,ident,name=bp_dns_identity(state);route=cf_route(zone,token)
    m={"schema":2,"zone":zone,"label":label,"identity":ident,"domain":name,"zone_id":route.split("/")[1],
       "port":port,"public_port":ext,"entry_family":entry,"exit_family":exitmode,"dynamic":False,"owned":True,
       "marker":"ViaZen browser "+label+" | host:"+ident+" | txn:"+secrets.token_hex(12),"records":[],"pending_ip":""}
    raw=ip_identity(state.get("address",""));nat=bool((state.get("nat_ipv4") or {}).get("enabled") or state.get("fed_nat") or raw and raw.version==6)
    ips=bp_host_family_ips()
    if not ips[6]:raise Stop("没有本机稳定公网 IPv6。")
    ip6=ips[6][0] if len(ips[6])==1 else valid_ip(ask("选择已配置的稳定公网 IPv6："+", ".join(ips[6])),6)
    if ip6 not in ips[6]:raise Stop("所选公网 IPv6 未在本机就绪。")
    addresses={"AAAA":ip6}
    if entry=="dual":
        if nat:
            cfg=bp_dns_source_cfg(zone,m["zone_id"]);opts=[host(h) for h in cfg["hosts"] if h.endswith("."+zone) and h!=name]
            if not opts:raise Stop("没有可信原 DDNS 来源。")
            m["dynamic"]=True;m["source"]=host(ask("确认原 DDNS 来源（仅查询）："+", ".join(opts),opts[0] if len(opts)==1 else None))
            if m["source"] not in opts:raise Stop("原 DDNS 来源未确认。")
            addresses["A"],m["source_id"]=bp_dns_source_value(m,token,first=True)
            if not confirm("已确认服务商动态共享 IPv4 与 IPv6 的 "+str(port)+" 均指向本机独立 TCP 端口，且不是 SSH 或联邦端口"):raise Stop("映射未确认。")
        else:addresses["A"]=bp_dns_static_ip(state)
    rows=bp_dns_rows(token,route,name)
    existing={row["type"]:row for row in rows}
    if len(existing)!=len(rows) or set(existing)-addresses.keys():raise Stop("专用域名有冲突记录；不覆盖。")
    for k in ("A","AAAA"):
        if k not in addresses:continue
        row=existing.get(k);r={"type":k,"ip":addresses[k],"owned":row is None,"id":row["id"] if row else ""}
        if row and (not bp_set_matches(row,m,r) or m["dynamic"] and k=="A"):raise Stop("已有记录不匹配或动态 A 归属未知；绝不接管。")
        m["records"].append(r)
        print("计划",("新建" if r["owned"] else "复用但不认领"),k,name,"→",r["ip"])
    m.update(ip=m["records"][0]["ip"],record_id=m["records"][0]["id"],owned=any(r["owned"] for r in m["records"]))
    return bp_set_validate(m)

def bp_set_still_current(state,m,token,*,confirm_mapping=False):
    if bp_dns_identity(state)!=(m["zone"],m["label"],m["identity"],m["domain"]):raise Stop("本机归属已变化。")
    local=bp_host_family_ips()
    for r in m["records"]:
        if r["type"]=="AAAA":
            if r["ip"] not in local[6]:raise Stop("IPv6 地址已变化，停止。")
        elif m["dynamic"]:
            ip,rid=bp_dns_source_value(m,token)
            if ip!=r["ip"] or rid!=m["source_id"]:raise Stop("原 DDNS 来源变化，停止。")
            if confirm_mapping and not confirm("再次核对共享 IPv4 端口映射与 IPv6 直连端口仍为 "+str(m["port"])):raise Stop("未确认 NAT。")
        elif bp_dns_static_ip(state)!=r["ip"]:raise Stop("IPv4 地址已变化。")

def bp_set_wait(m,token):
    wanted={r["ip"] for r in m["records"]};public="unavailable";local="unavailable"
    def check():
        loc,ips=bp_dns_local_snapshot(m["domain"])
        if ips-wanted:raise Stop("本机 DNS 与计划冲突。")
        return ("ready" if loc=="ok" and ips==wanted else "pending" if loc in ("ok","missing") else "unavailable")
    for i,delay in enumerate(BP_DNS_WAIT_DELAYS):
        if delay:time.sleep(delay)
        local=check()
        if i in (0,3,len(BP_DNS_WAIT_DELAYS)-1) or local=="ready":public=bp_family_public_status(m["domain"],wanted)
        if (local,public)==("ready","ready"):
            bp_set_verify(m,token);bp_set_still_current(current(),m,token);return
        if i<len(BP_DNS_WAIT_DELAYS)-1:print("等待 DNS；本机",local,"公共",public,"下次复查",BP_DNS_WAIT_DELAYS[i+1],"秒。",flush=True)
    bp_set_verify(m,token)
    if m["owned"] and "unavailable" not in (local,public) and confirm("Cloudflare 归属已核实，缓存尚未一致；仅保留记录及待办，不发证、不开放端口"):
        bp_set_verify(m,token);bp_set_still_current(current(),m,token)
        if bp_family_public_status(m["domain"],wanted)!="unavailable" and check()!="unavailable":
            m["await_local"]=True;bp_dns_pending_save(m)
            raise BrowserDnsPending("记录已保留；稍后选择 14 → 1 → 8 → 3 续接，无须重复创建。")
    raise Stop("专用 DNS 未通过全部检查，不启动代理。")

def bp_set_prepare(m,token,resume):
    bp_set_validate(m);bp_dir(BP_HOME,True);p=bp_dns_pending()
    if resume:
        bp_dir(p)
        if bp_dns_private_json(p/"journal.json")!=m or not m.get("await_local") or bp_dns_token(p/"token")!=token:raise Stop("待办身份不符。")
        bp_set_verify(m,token)
    else:
        if p.exists() or p.is_symlink():raise Stop("先核对已有 DNS 待办。")
        p.mkdir(mode=0o700);bp_dns_pending_save(m);atomic(p/"token",token+"\n",0o600)
        route=bp_dns_route(m,token)
        for r in m["records"]:
            rows=bp_set_verify(m,token,partial=True)
            if r["owned"]:
                if r["type"] in rows:raise Stop("确认后发现并发记录，停止。")
                made=cloudflare(token,"POST",route,{"type":r["type"],"name":m["domain"],"content":r["ip"],"proxied":False,"ttl":120,"comment":m["marker"]+" | "+r["type"]})
                rid=made.get("id","")
                if not BP_DNS_ID.fullmatch(rid):raise Stop("未得到唯一新增记录 ID。")
                r["id"]=rid;m["record_id"]=m["records"][0]["id"];bp_dns_pending_save(m)
        bp_set_verify(m,token)
    bp_set_wait(m,token)
    if m.pop("await_local",False):bp_dns_pending_save(m)

def bp_set_delete(m,token):
    if not m["owned"]:return "reused"
    try:actual=bp_set_verify(m,token,partial=True,match_pending=True)
    except Stop:return "changed"
    route=bp_dns_route(m,token)
    for r in m["records"]:
        if r["owned"] and r["type"] in actual:
            rid=actual[r["type"]]["id"];row=cloudflare(token,"GET",route+"/"+rid,missing_ok=True)
            if not row:continue
            if not bp_set_matches(row,m,r,match_pending=True) or row.get("id")!=rid:return "changed"
            cloudflare(token,"DELETE",route+"/"+rid)
            if any(x["id"]==rid for x in bp_dns_rows(token,route,m["domain"])):raise Stop("删除后未核实。")
    return "deleted"

def bp_set_sync(m,token,d):
    rows=bp_set_verify(m,token,match_pending=True);r=m["records"][0]
    pending=m.get("pending_ip")
    if pending and rows["A"]["content"]==pending:
        r["ip"]=m["ip"]=pending;m["pending_ip"]="";atomic(d/"dns.json",json.dumps(m))
    ip,rid=bp_dns_source_value(m,token)
    if rid!=m["source_id"]:raise Stop("原 DDNS 来源编号改变。")
    if ip==r["ip"]:
        if m.get("pending_ip"):m["pending_ip"]="";atomic(d/"dns.json",json.dumps(m))
        return "unchanged"
    bp_dns_save_runtime_deny(ip,r["ip"])
    m["pending_ip"]=ip;atomic(d/"dns.json",json.dumps(m))
    rows=bp_set_verify(m,token,match_pending=True)
    if rows["A"]["content"]!=r["ip"]:raise Stop("写前 A 记录已变化。")
    cloudflare(token,"PATCH",bp_dns_route(m,token)+"/"+r["id"],{"content":ip})
    rows=bp_set_verify(m,token,match_pending=True)
    if rows["A"]["content"]!=ip:raise Stop("新的动态 A 记录未核实。")
    r["ip"]=m["ip"]=ip;m["pending_ip"]="";atomic(d/"dns.json",json.dumps(m))
    return "updated"


def bp_lifecycle(mode,action):
    d,u=bp_paths(mode);c=bp_conf(mode);meta=bp_dns_meta(mode)
    if action=="show":
        print("类型",mode.upper(),"主机",c["host"],"端口",c["public_port"],"用户名",c["user"])
        if mode=="https":
            policy,sources=bp_access(c)
            print("入口地址族",c.get("entry_family","ipv4")," 出口地址族",c.get("exit_family","dual"),"；双栈自动不保证固定地址")
            print("本地端口",c["port"],"访问方式","严格（受信来源）" if policy=="strict" else "灵活（公网 IPv4，认证必需）")
            print("已保存的严格来源","、".join(sources) or "无","；灵活模式不按此列表限制")
        else:print("本地端口",c["port"],"允许来源",c["allow"])
        print("运行中" if not bp_sys("is-active","--quiet",u.name,check=False) else "已停止")
        if mode=="https" and bp_gate_is_blocked(mode):print("独立端口已处于故障阻断状态；核对停用后按需启用。")
        if meta:
            for record in meta.get("records",[{"type":"A","owned":meta["owned"]}]):
                print("DNS",record["type"],"独立动态（跟随原 DDNS）" if record["type"]=="A" and meta["dynamic"] else "本工具创建" if record["owned"] else "复用灰云（不认领）")
            if meta["dynamic"]:
                print("独立 DDNS 定时任务", "运行中" if active(BP_DNS_TIMER) else "已停止","来源",meta["source"])
        if mode=="https" and (bp_dns_pending().exists() or bp_dns_pending().is_symlink()):
            print("存在待处理独立 DNS；请核对本模块状态，必要时用菜单 8 安全恢复。")
        if mode=="ssh":subprocess.run(["ssh-keygen","-lf",str(d/"sshkey.pub")],check=True)
        return
    if action=="start":
        if mode=="https" and bp_gate_is_blocked(mode) and bp_sys("is-active","--quiet",u.name,check=False)==0:
            raise Stop("故障阻断下仍有活动服务；先选择 3 停用并核实旧会话，再按需换密和启用。")
        try:
            status,_=bp_runtime_status()
            if status=="legacy":bp_upgrade_runtime()
            elif status!="current":raise Stop("独立代理运行引擎未就绪。")
            if meta and meta["dynamic"]:bp_dns_sync(allow_stopped=True)
            bp_start(mode)
            if meta and meta["dynamic"]:bp_dns_timer(True)
        except BaseException:
            try:
                if meta and meta["dynamic"]:bp_dns_timer(False)
            finally:
                bp_stop_fail_closed(mode,u)
            raise
        return
    if action=="policy":
        if mode!="https":raise Stop("仅 HTTPS 支持访问方式。")
        if not sys.stdin.isatty() or not sys.stdout.isatty():raise Stop("仅可在私密交互终端操作。")
        bp_change_policy(c)
        return
    if action=="rotate" or action=="allow":
        bp_ssh_security_gate(mode)
        import secrets,hashlib
        if not sys.stdin.isatty() or not sys.stdout.isatty():raise Stop("仅可在私密交互终端操作。")
        if not confirm("只修改此模式，活动连接会中断，被移除的来源或旧密码不再授权"):return
        pw=None
        if action=="allow":
            if mode=="socks5":raise Stop("SOCKS5 始终限回环。")
            policy,sources=bp_access(c)
            sources=bp_allow_set(ask("新的受信来源公网 IP / CIDR（与入口地址族一致）（逗号分隔，最多 12 项）",",".join(sources) or None))
            c=bp_access_config(c,policy,sources)
            if policy=="flexible":print("仅更新预留严格模式来源；当前灵活方式仍要求TLS与账号密码，不限制所选入口地址族的公网来源。")
        else:
            pw=secrets.token_urlsafe(30);c={**c,"digest":hashlib.sha256(pw.encode()).hexdigest()}
        bp_reconfigure(mode,c)
        if pw:print("新密码只显示一次：",pw,"；已运行的旧连接已终止。")
        return
    if not confirm("停止该独立代理" if action=="stop" else "移除此模式及其专用凭据"):return
    allowed={"config","sshkey","sshkey.pub","key","cert","allow-firewall"} | ({"dns.json","dns-token"} if meta else set())
    if action=="remove" and any(x.is_symlink() or x.name not in allowed or not x.is_file() for x in d.iterdir()):raise Stop("发现未知文件，未删除。")
    try:
        if meta and meta["dynamic"]:bp_dns_timer(False,remove=action=="remove")
    finally:
        # A timer failure must not leave the local proxy intentionally reachable.
        bp_stop_fail_closed(mode,u)
    if action=="remove":
        bp_dns_remove_record(meta,d)
        bp_detach(mode,c)
        u.unlink()
        for x in d.iterdir():x.unlink()
        d.rmdir();bp_sys("daemon-reload")
        bp_clean_empty()
# Independent HTTPS endpoint address-family contract. No S-UI state writes.
BP_V6_DENY=("::/96","::ffff:0:0/96","64:ff9b::/96","64:ff9b:1::/48","100::/64","2001::/23","2001:db8::/32","2002::/16","3fff::/20","5f00::/16","fc00::/7","fe80::/10","ff00::/8")
def bp_families(choice):
    if choice not in ("ipv4","ipv6","dual"):raise Stop("未知地址族，拒绝变更。")
    return (4,6) if choice=="dual" else (4,) if choice=="ipv4" else (6,)

def bp_select_family(label,default):
    values=("ipv4","ipv6","dual")
    ans=menu_choice(label+"：1 仅 IPv4；2 仅 IPv6；3 双栈"+("自动（可切换）" if "出口" in label else "")+"；0 取消",range(4),values.index(default)+1)
    if ans=="0":raise Stop("已取消，未改动。")
    return values[int(ans)-1]

def bp_host_family_ips():
    try:data=json.loads(output(["ip","-j","addr","show","scope","global"]))
    except (OSError,ValueError,Stop):return {4:[],6:[]}
    out={4:[],6:[]}
    for iface in data:
        if "UP" not in iface.get("flags",[]):continue
        for record in iface.get("addr_info",[]):
            bad=("tentative","dadfailed","deprecated","temporary")
            if any(record.get(k) for k in bad) or set(record.get("flags") or ())&set(bad) or str(record.get("preferred_life_time",""))=="0":continue
            try:ip=ipaddress.ip_address(record.get("local",""))
            except ValueError:continue
            if not ip.is_global or ip.is_multicast or ip.is_reserved or getattr(ip,"ipv4_mapped",None):continue
            if any(ip in ipaddress.ip_network(n) for n in (*BP_SOURCE_DENY,*BP_V6_DENY)):continue
            out[ip.version].append(str(ip))
    return out

def bp_family_report(*,check=False):
    ips=bp_host_family_ips()
    print("本机公网候选（不代表公网可达；NAT 映射/出口须单独核对）：IPv4",", ".join(ips[4]) or "未发现","；IPv6",", ".join(ips[6]) or "未发现")
    if not check:return ips
    if not confirm("由此 VPS 分别使用 IPv4 和 IPv6 向 Cloudflare 发起一次 HTTPS 出口查询（不是浏览器端验收）"):return ips
    for v in (4,6):
        try:
            result=subprocess.run(["curl","-q","--noproxy","*","--max-time","8","--proto","=https","-"+str(v),"-fsS","https://www.cloudflare.com/cdn-cgi/trace"],capture_output=True,text=True,check=True,timeout=10)
            values=re.findall(r"(?m)^ip=([a-fA-F0-9:.]+)\s*$",result.stdout)
            if len(values)!=1:raise ValueError()
            address=valid_ip(values[0],v)
            print("VPS 直连实际 IPv"+str(v)+" 出口",address)
        except (ValueError,Stop,OSError,subprocess.SubprocessError):
            print("VPS IPv"+str(v)+" 出口未验证（不代表已确认不可用）。")
    return ips

def bp_manual_family_addrs(domain,entry,state):
    if entry=="ipv4":return bp_addrs(domain)
    status,ips=bp_dns_local_snapshot(domain)
    if status!="ok" or {ipaddress.ip_address(ip).version for ip in ips}!=set(bp_families(entry)):
        raise Stop("专用域名的 DNS 地址族与所选入口不匹配。")
    local=bp_host_family_ips()
    for ip in ips:
        obj=ipaddress.ip_address(ip)
        if not obj.is_global or ip not in local[obj.version]:
            raise Stop("静态入口必须指向本机核实地址；动态 IPv4 请选自动 DDNS 路径。")
    if not bp_family_public_status(domain,ips)=="ready":raise Stop("两公共 DNS 未与本机逐项一致；不启动。")
    return sorted(ips)

def bp_family_public_status(domain,ips):
    expected={str(ipaddress.ip_address(ip)) for ip in ips};pending=False;unavailable=False
    for resolver in PUBLIC_DNS_RESOLVERS:
        for qtype,v in ((1,4),(28,6)):
            try:data=dns_response(resolver,domain,qtype)
            except (Stop,OSError,ValueError,KeyError,TypeError):unavailable=True;continue
            if not isinstance(data,dict) or data.get("TC") or data.get("Status") not in (0,3) or not isinstance(data.get("Answer",[]),list):
                unavailable=True;continue
            found=set()
            for row in data.get("Answer",[]):
                if not isinstance(row,dict) or row.get("type")!=qtype or str(row.get("name","")).rstrip(".").lower()!=domain:
                    raise Stop("公共 DNS 应答含别名/未知记录或名称冲突；不启动。")
                try:ip=ipaddress.ip_address(row.get("data",""))
                except ValueError:raise Stop("公共 DNS 返回无效地址。") from None
                if ip.version!=v:raise Stop("DNS 地址族错误。")
                found.add(str(ip))
            wanted={ip for ip in expected if ipaddress.ip_address(ip).version==v}
            if found-wanted:raise Stop("公共 DNS 与授权计划冲突；不启动。")
            if found!=wanted or data["Status"]!=0:pending=True
    return "unavailable" if unavailable else "pending" if pending else "ready"

def bp_family_route(choice):
    # Kernel route lookup is local only: does not send a packet to either address.
    versions=bp_families(choice);ok=[]
    for v in versions:
        dst="2001:4860:4860::8888" if v==6 else "8.8.8.8"
        try:
            result=subprocess.run(["ip","-j","-"+str(v),"route","get",dst],capture_output=True,text=True,check=True,timeout=3)
            rows=json.loads(result.stdout)
            if not any(row.get("dev") and row.get("type","unicast")=="unicast" and row["dev"]!="lo" for row in rows):raise ValueError()
            ok.append(v)
        except (ValueError,TypeError,KeyError,OSError,subprocess.SubprocessError):pass
    print("内核有出站路由：",", ".join("IPv"+str(v) for v in ok) or "无","（只查路由，不代表目标可达或已验明公网 IP）")
    if not ok or choice!="dual" and len(ok)!=len(versions):raise Stop("所选固定出口没有对应系统路由；不安装、不切换。")
    return ok

def bp_change_exit():
    if not sys.stdin.isatty() or not sys.stdout.isatty():raise Stop("请在私密交互终端操作。")
    c=bp_conf("https");old=c.get("exit_family","dual")
    mode=bp_select_family("出口地址族",old)
    if mode==old:print("保持现有出口，无需重启。");return
    bp_family_route(mode)
    if not confirm("只修改浏览器 HTTPS 出口为 "+mode+"；活动代理连接将断开，域名、端口、证书及账号密码保持原样"):return
    # Leave a dev.5 client's entry-family unset: old strict/ACL semantics remain valid.
    bp_reconfigure("https",{**c,"exit_family":mode})
    print("浏览器 HTTPS 出口已更新：",mode,"；请在指纹浏览器实测（仅选单栈不会跨族回退）。")

def bp_https_wizard(dns_choice=None):
    style=menu_choice("HTTPS 部署：1 智能（推荐；IPv4 入，固定 IPv4 出） 2 详细（自选出入口） 0 返回",range(3),1)
    if style=="0":return
    state=current();ips=bp_family_report()
    if style=="1":entry=exitmode="ipv4"
    else:
        entry=bp_select_family("入口地址族","ipv4");exitmode=bp_select_family("出口地址族","ipv4")
    if 6 in bp_families(entry) and not ips[6]:raise Stop("未检测到稳定公网 IPv6 入口，未安装。")
    bp_family_route(exitmode)
    ds=dns_choice or menu_choice("DNS：1 自动（按服务器既有编号） 2 手工已有专用域名 0 返回",range(3),1 if style=="1" else 2)
    if ds=="0":return
    return bp_install("https",dns_choice=ds,families=(entry,exitmode),smart=style=="1")

def bp_install(mode,dns_choice=None,*,resume=False,families=None,smart=False):
    bp_ssh_security_gate(mode)
    import secrets,hashlib
    d,u=bp_paths(mode);public=mode!="socks5";src="";files={};meta=None;token=""
    if not sys.stdin.isatty() or not sys.stdout.isatty():raise Stop("请在交互 SSH 终端启用。")
    if d.exists() or d.is_symlink() or u.exists() or u.is_symlink() or bp_sys("cat",u.name,check=False)==0:raise Stop("模式已安装或名称有冲突，未覆盖。")
    if resume and (mode!="https" or dns_choice!="1"):raise Stop("仅 HTTPS 自动 DNS 等待事务可续接。")
    if mode=="https" and not resume and (bp_dns_pending().exists() or bp_dns_pending().is_symlink()):raise Stop("先用菜单 14 → 1 → 8 核对上次待处理 DNS。")
    if not STATE.is_file():raise Stop("请先完成 ViaZen 核心安装。")
    state=current()
    entry,exitmode=families or ("ipv4","dual" if resume else "ipv4")
    bp_families(entry);bp_families(exitmode)
    auto=False
    if mode=="https":
        choice=dns_choice or menu_choice("DNS 设置：1 自动专用灰云 A（按既有服务器编号）；2 手工已有专用域名；0 跳过",range(3),2)
        if choice=="0":return
        if choice not in ("1","2"):raise Stop("DNS 选择无效。")
        auto=choice=="1"
    if auto:
        zone,label,identity,domain=bp_dns_identity(state)
        if resume:
            bp_dir(bp_dns_pending())
            meta=bp_dns_meta_valid(bp_dns_private_json(bp_dns_pending()/"journal.json"))
            token=bp_dns_token(bp_dns_pending()/"token")
            bp_dns_resume_context(state,meta,token)
            entry,exitmode=meta.get("entry_family","ipv4"),meta.get("exit_family","dual")
    else:
        domain=host(ask("专用域名（所选入口地址族须匹配，不得复用管理、订阅或节点域名）")) if public else "127.0.0.1"
    if public:
        protect_domain(domain)
        def contains(o):
            if isinstance(o,dict):return any(contains(v) for v in o.values())
            if isinstance(o,list):return any(map(contains,o))
            return isinstance(o,str) and (o.lower().rstrip(".")==domain or "://"+domain+"/" in o.lower() or "://"+domain+":" in o.lower())
        if contains(state) or (SUBSTATE.is_file() and contains(json.loads(SUBSTATE.read_text()))):raise Stop("域名已被现有服务使用。")
    ips=(bp_addrs(domain) if entry=="ipv4" else bp_manual_family_addrs(domain,entry,state)) if public and not auto else []
    policy,sources=bp_prompt_https_access() if mode=="https" else ("strict",[])
    if mode=="https":bp_access_config({"mode":"https","entry_family":entry,"exit_family":exitmode},policy,sources)
    allow=(sources[0] if sources else "") if public else "127.0.0.1/32"
    raw=ip_identity(state.get("address",""))
    nat=bool(auto and entry!="ipv6" and ((state.get("nat_ipv4") or {}).get("enabled") or state.get("fed_nat") or raw and raw.version==6))
    if resume:
        port=bp_port(str(meta["port"]));ext=bp_port(str(meta["public_port"]))
    elif smart and not nat:
        port=ext=24443
        if port in bp_reserved():raise Stop("推荐端口 24443 非空闲，请选择详细部署并指定其他空闲端口。")
    else:
        port=bp_port(ask("实际已映射的本机专用 TCP 端口（不可使用 SSH 或联邦端口）" if nat else "本机专用 TCP 端口（不可使用 SSH 或联邦端口）",None if nat else {"https":24443,"ssh":24222,"socks5":21080}[mode]))
        ext=bp_port(ask("服务商实际公网映射 TCP 端口；直连与本机相同",None if nat else port)) if public else port
    if public and entry!="ipv4" and port!=ext:raise Stop("IPv6/双栈入口需相同内外 TCP 端口；不同映射请用 IPv4 入口。")
    if {port,ext}&bp_reserved():raise Stop("端口已监听、已保留或被原有部署引用；请选择其他端口。")
    if auto:
        if not resume:
            print("只读核对指定区域和专用 DNS；此时不会创建记录。请提供仅目标区域的 Token。")
            token=cloudflare_token()
            meta=bp_dns_plan(state,token,port,ext) if entry=="ipv4" else bp_set_plan(state,token,port,ext,entry,exitmode)
            meta["exit_family"]=exitmode
        elif not meta.get("await_local"):
            raise Stop("不是可以续接的等待事务。")
        if meta["dynamic"]:bp_dns_timer_check()
        ips=[r["ip"] for r in meta["records"]] if meta.get("schema")==2 else [meta["ip"]]
    print("仅此独立入口：",mode,domain,ext,"→ 本地",port,"来源",
          ("所选入口的公网来源（灵活，TLS与认证必需）" if policy=="flexible" else "、".join(sources) or allow),
          "。只涉及此代理专用端口；不修改原 DNS 或订阅。")
    if mode=="https":print("入口",entry,"；严格出口" if exitmode!="dual" else "；自动出口",exitmode)
    if public:print("请确认服务商实际公网入口、映射和访问限制。只提供 TCP 网页目标 80/443，不开放管理网段。")
    if not confirm("授权上述专用 DNS 计划并安装启动（其余模式保持原状）" if auto else "准备安装并启动此模式（其余模式保持原状）"):return
    created=False;dns_staged=False;shown=False
    try:
        if meta:
            # Only this invocation may start a new transaction; errors reconcile through its journal.
            dns_staged=True
            bp_dns_prepare(meta,token,resume=resume)
        if mode=="https":
            data,src=certificate_material([domain],"browser-https",dns_token=token if auto else "",**({"force_dns01":True} if smart and auto else {}));files.update(zip(("cert","key"),data))
        if meta:
            bp_dns_assert_exact(meta,token)
            wanted={r["ip"] for r in meta["records"]} if meta.get("schema")==2 else {meta["ip"]}
            local,addresses=bp_dns_local_snapshot(domain)
            if local!="ok" or addresses!=wanted or bp_family_public_status(domain,wanted)!="ready":raise Stop("签发后解析结果已变化；未启动服务。")
        pw=secrets.token_urlsafe(30)
        c={"managed":BP_MARK,"mode":mode,"host":domain,"port":port,"public_port":ext,"bind":"0.0.0.0" if public else "127.0.0.1","allow":allow,"user":"vz"+secrets.token_hex(5),"digest":hashlib.sha256(pw.encode()).hexdigest(),"deny_addresses":ips,"certificate_source":src}
        if mode=="https":
            c.update(entry_family=entry,exit_family=exitmode,bind="::" if entry=="ipv6" else "0.0.0.0")
            c=bp_access_config(c,policy,sources)
        for base in (BP_HOME,BP_LIB):bp_dir(base,True)
        runtime=BP_LIB/"runtime.py"
        runtime_status,_=bp_runtime_status()
        BP_LIB.chmod(0o755)
        if runtime_status=="legacy":bp_upgrade_runtime()
        elif runtime_status=="missing":atomic(runtime,BP_RUNTIME,0o644)
        d.mkdir(mode=0o700);created=True
        for k,v in files.items():atomic(d/k,v)
        atomic(d/"config",json.dumps(c))
        if meta:bp_dns_store(meta,d)
        atomic(u,bp_unit(mode,c),0o644);bp_start(mode)
        if mode=="https":bind_certificate(src,d/"cert",d/"key",u.name,domain,port)
        if meta and meta["dynamic"]:
            bp_lifecycle(mode,"show")
            print("独立密码只显示一次：",pw)
            shown=True
            print("请从已授权的外部浏览器网络真实检查 HTTPS 证书、端口、独立账号密码与预期出口，不要仅看本机监听。")
            if not confirm("外部实测 HTTPS 代理可用、真实 NAT 映射正确"):
                raise Stop("未确认外部 NAT 可达，停止本模式并撤回本事务新建的 DNS。")
            bp_dns_timer(True)
        if meta:bp_dns_pending_clear()
    except BrowserDnsPending:
        if not dns_staged or created or not meta or not meta.get("await_local"):
            if dns_staged:bp_dns_rollback(meta)
            raise Stop("等待状态不一致；不启动服务。")
        # Known pending outcome: exact owned A, no certificate/service/ACL was created.
        raise
    except BaseException:
        if created:
            if u.exists():
                bp_stop_unit(u);u.unlink();bp_sys("daemon-reload")
            bp_gate(mode,False)
            if meta and meta["dynamic"]:bp_dns_timer(False,remove=True)
            bp_detach(mode,c)
            for k in ("config","cert","key","dns.json","dns-token"):(d/k).unlink(missing_ok=True)
            d.rmdir()
        if dns_staged:bp_dns_rollback(meta)
        bp_clean_empty()
        raise
    if not shown:
        bp_lifecycle(mode,"show")
        print("独立密码只显示一次：",pw)
    print("本机已监听；请在浏览器中检查连接。普通公网模式的服务商映射与客户端公网可达性仍须实测。")

# dev.6.1 diagnostics, bounded admission change and exact verified engine rollback.
BP_CAPACITY_PREVIOUS=("0ee64ff5522c5c95a643bffd05ed6722ecb0fef06e18f86061748653c019d641","3dbd133f678f9aedf56588088d5fdecb80cbd48320b09d5efcd25cbb61b59748")
def bp_saved_runtime(data,*,write=False):
    sha=hashlib.sha256(data).hexdigest()
    if sha not in BP_CAPACITY_PREVIOUS:raise Stop("未识别的旧引擎；不能建立回退文件。")
    bp_dir(BP_LIB)
    p=BP_LIB/("runtime-backup-"+sha+".py")
    if p.is_symlink():raise Stop("回退引擎路径异常。")
    if not p.exists():
        if not write:raise Stop("尚无此旧引擎的回退备份。")
        atomic(p,data,0o644)
    if not p.is_file() or p.stat().st_uid!=0 or p.stat().st_mode&0o022 or p.read_bytes()!=data:raise Stop("旧引擎备份不一致。")
    return p.read_bytes()

def bp_capacity_status():
    c=bp_conf("https");d,u=bp_paths("https");status,raw=bp_runtime_status()
    h=hashlib.sha256(raw).hexdigest() if raw else ""
    print("磁盘引擎：",("dev.6.1" if status=="current" else "dev.6" if h==BP_CAPACITY_PREVIOUS[0] else "旧版（需要选13启用新引擎）"))
    print("独立服务资源状态（无访问地址、账号、密码或请求内容）：")
    props=("ActiveState","SubState","MainPID","MemoryCurrent","MemoryPeak","MemoryMax","TasksCurrent","TasksMax","LimitNOFILE","NRestarts")
    try:
        out=subprocess.check_output(["systemctl","show",u.name,*["-p"+k for k in props]],text=True,timeout=5)
        values={}
        for line in out.splitlines():
            k,_,v=line.partition("=")
            if k in props and re.fullmatch(r"[a-zA-Z0-9_()-]{1,32}",v):values[k]=v;print(k+"="+v)
        pid=values.get("MainPID","")
        if pid.isdigit() and int(pid)>0:
            try:print("OpenFD="+str(len(list((Path("/proc")/pid/"fd").iterdir()))))
            except OSError:pass
        else:print("未运行，不把磁盘文件等同于当前服务。")
        # Filter exact known numeric telemetry from this module; never print raw journal or message content.
        out=subprocess.check_output(["journalctl","--no-pager","-u",u.name,"--since=-10min","-n","120","-o","cat"],text=True,timeout=8)
        good=[]
        for line in out.splitlines():
            if re.fullmatch(r"browser pressure v1 profile=(?:standard|conservative|loopback)(?: (?:total|active|cold_pending|warm_pending|peak_total|peak_pending|cap_total|cap_cold|cap_warm)=[0-9]{1,9}){9} counters (?:none|[a-z0-9-]+=[0-9]{1,9}(?:,[a-z0-9-]+=[0-9]{1,9})*)",line) or re.fullmatch(r"admission counters [a-z0-9-]+=[0-9]{1,9}(?:,[a-z0-9-]+=[0-9]{1,9})*",line):good.append(line)
        for line in good[-8:]:print(line)
        if not good:print("最近10分钟无可显示的数值摘要；不代表零拒绝，检查服务是否运行并等待统计。")
    except (OSError,subprocess.SubprocessError):print("暂无法读取 systemd 压力；不更改服务。")
    print("total=总连接（含认证前），active=已认证，cold/warm_pending=认证前队列（warm 仍必须重新验证密码），capacity=容量限制，admission-rate=接入频率，auth-bad=认证失败，target-port=目标非TCP80/443，http-unsupported=非CONNECT。日志按周期汇总，重启计数重新开始。")

def bp_capacity_activate():
    bp_conf("https")
    if not sys.stdin.isatty() or not sys.stdout.isatty():raise Stop("只允许交互终端。")
    status,raw=bp_runtime_status()
    if status=="current":
        print("新版引擎已在磁盘；请从菜单12核对运行中的实际压力数据。")
        return
    if status!="legacy":raise Stop("没有受支持的旧引擎。")
    if not confirm("仅切换独立 HTTPS 容量引擎。当前 HTTPS 连接可能短暂中断；原账号密码、证书、DNS、端口及现有 VPN 保留"):return
    bp_upgrade_runtime()
    bp_capacity_status()

def bp_capacity_revert():
    c=bp_conf("https")
    if not sys.stdin.isatty() or not sys.stdout.isatty():raise Stop("只允许交互终端。")
    status,_=bp_runtime_status()
    if status!="current":print("新版容量引擎未启用；不重复回退。");return
    previous=None
    for sha in BP_CAPACITY_PREVIOUS:
        p=BP_LIB/("runtime-backup-"+sha+".py")
        if not p.exists() and not p.is_symlink():continue
        if p.is_symlink() or not p.is_file() or p.stat().st_uid!=0 or p.stat().st_mode&0o022:raise Stop("回退引擎路径异常。")
        previous=p.read_bytes()
        if hashlib.sha256(previous).hexdigest()!=sha:raise Stop("回退引擎哈希不符。")
        break
    if previous is None:raise Stop("尚无已确认旧引擎备份，未改动。")
    if not confirm("恢复已保存的旧容量引擎；当前 HTTPS 连接会断开。不移除代理、证书或其他服务"):return
    bp_upgrade_runtime(replacement=previous)
    print("恢复完成。若再次选择启用新版、修改代理设置或通过维护菜单启动，可能重新安装新版引擎。")
    bp_capacity_status()

def browser_proxy_menu(dns_choice=None):
    print("独立浏览器代理（默认关闭，不进节点或订阅）。1 HTTPS（推荐）  2 SSH（依赖安全审查暂缓）  3 SOCKS5（仅本机）  0 返回")
    v=menu_choice("选择类型",range(4),0)
    if v=="0":return
    mode=BP_MODES[int(v)-1]
    print("1 安装  2 状态及连接资料  3 停用  4 启用  5 换密码  6 移除  7 改受信来源"+("  8 DNS待处理恢复  9 严格/灵活访问切换  10 独立出口地址族  11 核对本机出口  12 连接压力诊断  13 启用新版容量引擎  14 恢复上一引擎" if mode=="https" else "")+"  0 返回")
    a=menu_choice("操作",range(15) if mode=="https" else range(8),0)
    try:
        if a=="1":
            if mode=="https":bp_https_wizard(dns_choice)
            else:bp_install(mode,dns_choice=dns_choice)
        elif a=="10" and mode=="https":bp_change_exit()
        elif a=="11" and mode=="https":bp_family_report(check=True)
        elif a=="12" and mode=="https":bp_capacity_status()
        elif a=="13" and mode=="https":bp_capacity_activate()
        elif a=="14" and mode=="https":bp_capacity_revert()
        elif a=="8":bp_dns_pending_recover()
        elif a=="9":bp_lifecycle(mode,"policy")
        elif a!="0":bp_lifecycle(mode,{"2":"show","3":"stop","4":"start","5":"rotate","6":"remove","7":"allow"}[a])
    except (OSError,ValueError,KeyError,subprocess.SubprocessError) as e:raise Stop("浏览器代理操作未成功："+type(e).__name__+"。请看本模块状态，原节点和管理 SSH 未更改。") from None


# Opt-in ACLs live outside the federation. Only our comment-labelled rules are modified.
BP_ANCHOR="type filter hook input priority -20; policy accept;"
BP_COMMENT="viazen-browser-"
def bp_acl_lines(mode):
    d,u=bp_paths(mode);flag=d/"allow-firewall"
    if mode=="socks5" or not flag.exists():return []
    c=bp_conf(mode)
    if flag.is_symlink() or not flag.is_file() or flag.stat().st_uid!=0 or flag.read_text() not in (BP_MARK,BP_BLOCK_MARK):raise Stop("代理 ACL 标记异常。")
    port=bp_port(str(c["port"]))
    tag=BP_COMMENT+mode+"-v1"
    if flag.read_text()==BP_BLOCK_MARK:return [f'iifname != "lo" tcp dport {port} drop comment "{tag}"']
    policy,sources=bp_access(c)
    fam=c.get("entry_family","ipv4")
    versions=bp_families(fam)
    rows=[]
    if policy=="flexible":
        for v in versions:
            # Application independently requires a global non-transition address and TLS auth.
            keyword="ip" if v==4 else "ip6"
            addrset=("{ "+", ".join(BP_SOURCE_DENY)+" }") if v==4 else ("{ "+", ".join(BP_V6_DENY)+" }")
            rows.append(f'iifname != "lo" meta nfproto ipv{v} {keyword} saddr != {addrset} tcp dport {port} accept comment "{tag}"')
    else:
        if mode!="https":sources=[bp_allow(c["allow"])]
        for v in versions:
            allowed=[net for net in sources if ipaddress.ip_network(net).version==v]
            if not allowed:continue
            src=allowed[0] if len(allowed)==1 else "{ "+", ".join(allowed)+" }"
            keyword="ip" if v==4 else "ip6"
            rows.append(f'iifname != "lo" {keyword} saddr {src} tcp dport {port} accept comment "{tag}"')
    return rows+[f'iifname != "lo" tcp dport {port} drop comment "{tag}"']

def bp_guard_embed(text,modes=BP_MODES):
    if not any((bp_paths(mode)[0]/"allow-firewall").is_file() for mode in modes):return text
    rows=[row for mode in modes for row in bp_acl_lines(mode)]
    if not rows:return text
    if text.count(BP_ANCHOR)!=1:raise Stop("ViaZen 防火墙格式未知，未改动。")
    return text.replace(BP_ANCHOR,BP_ANCHOR+"\n    "+"\n    ".join(rows),1)
def bp_guard_live(mode,rows):
    tag=BP_COMMENT+mode+"-v1"
    result=subprocess.run(["nft","--handle","--json","list","chain","inet","viazen_guard","input"],capture_output=True,check=True,timeout=12)
    items=json.loads(result.stdout)["nftables"]
    handles=[int(v["rule"]["handle"]) for v in items if "rule" in v and v["rule"].get("comment")==tag]
    lines=["delete rule inet viazen_guard input handle "+str(h) for h in handles]
    lines+=["insert rule inet viazen_guard input "+row for row in reversed(rows)]
    if lines:
        data=("\n".join(lines)+"\n").encode()
        for check in (["--check"],[]):subprocess.run(["nft",*check,"-f","-"],input=data,capture_output=True,timeout=15,check=True)
def bp_gate(mode,on):
    if mode=="socks5":return
    d,u=bp_paths(mode);flag=d/"allow-firewall";marker=BP_COMMENT+mode+"-v1"
    if not GUARD.is_file() or GUARD.is_symlink() or not GUARD.stat().st_uid==0:raise Stop("找不到受管 ViaZen 防火墙，未开放端口。")
    if not on and not flag.exists() and ('comment "'+marker+'"') not in GUARD.read_text():return
    priorflag=flag.read_text() if flag.exists() and not flag.is_symlink() else None
    if flag.is_symlink() or (priorflag is not None and (flag.stat().st_uid!=0 or priorflag not in (BP_MARK,BP_BLOCK_MARK))):raise Stop("代理 ACL 标记异常。")
    old=GUARD.read_text()
    if old.count(BP_ANCHOR)!=1:raise Stop("防火墙格式非本版本，未作任何放行。")
    old_rows=[line.strip() for line in old.splitlines() if line.strip().endswith('comment "'+marker+'"')]
    clean="".join(l for l in old.splitlines(keepends=True) if not l.strip().endswith('comment "'+marker+'"'))
    try:
        if on=="blocked":atomic(flag,BP_BLOCK_MARK)
        elif on is True:atomic(flag,BP_MARK)
        else:flag.unlink(missing_ok=True)
        new=bp_guard_embed(clean,(mode,))
        bp_guard_live(mode,bp_acl_lines(mode))
        if old!=new:atomic(GUARD,new,GUARD.stat().st_mode&0o777)
    except BaseException:
        if priorflag is not None:atomic(flag,priorflag)
        else:flag.unlink(missing_ok=True)
        try:bp_guard_live(mode,old_rows)
        except (OSError,ValueError,subprocess.SubprocessError):raise Stop("ACL 回滚未核实，请保持新服务停用并检查菜单 08。")
        raise



def main_menu():
    restore_terminal()
    try:
        import readline
    except ImportError:
        pass
    print("ViaZen V"+RELEASE+" Ultimate")
    status()
    menu="""
01  首次智能部署 / 完整部署 / 继续未完成任务
02  节点管理 / 批量新增
03  远程订阅 / 二维码
04  网页后台 / 账号管理
05  Sub-Store 订阅聚合
06  CDN / Tunnel 入口管理
07  域名 / SSL / 自动续期
08  防火墙 / 端口 / SSH 防护
09  网络优化 / BBR / 带宽
10  网络体检 / 性能检测
11  备份 / 恢复 / 高级运维
12  私密交付中心 / 后台、订阅与二维码
13  Tsubasa 弱网隧道 / 加装、配对与移除
14  独立浏览器代理（可选，不进订阅）
00  退出"""
    print(menu)
    while True:
        try:
            selected=ask("请输入编号（? 显示菜单）",0)
            if selected=="?":
                print(menu)
                continue
            if selected.isascii() and selected.isdigit():
                selected=(selected.lstrip("0") or "0").zfill(2)
            if selected=="00":
                print("日常维护：bash /usr/local/lib/viazen/viazen.sh")
                return
            if selected=="10":
                network_check()
                continue
            if selected=="03":
                show_links(current(),select=True)
                continue
            if selected=="12":
                delivery_center(current())
                continue
            actions={"01":"部署或续接","02":"批量新增节点","04":"后台与账号维护","05":"Sub-Store 管理",
                     "06":"CDN / Tunnel 维护","07":"DNS / 证书维护","08":"防火墙 / SSH 维护",
                     "09":"网络参数维护","11":"备份 / 恢复 / 高级维护","13":"Tsubasa 弱网隧道"}
            actions["14"]="独立浏览器代理"
            if selected not in actions:
                print("无效编号。")
                continue
            with shell_lock(actions[selected]):
                if selected=="01": wizard()
                elif selected=="14": browser_proxy_menu()
                elif selected=="13": tsubasa_menu(current())
                elif selected=="02":
                    choose_action({"1":("批量新增节点",batch),
                                   "2":("自建节点中文显示名称管理",lambda: cn_node_naming_menu(current()))})
                elif selected=="04":
                    choose_action({"1":("部署总览",lambda: overview(current())),
                                   "2":("管理员账号维护",lambda: show_initial(current())),
                                   "3":("HTTPS 后台切换及恢复",lambda: manage_dashboard(current())),
                                   "4":("核对并同步 S-UI 实际端口与防火墙",lambda: reconcile_sui_ports(current()))})
                elif selected=="05": substore_info()
                elif selected=="06": ingress_menu(current())
                elif selected=="07":
                    choose_action({"1":("按入口配置 DNS",lambda: add_dns(current())),
                                   "2":("证书与自动续期",lambda: renew_check(current())),
                                   "3":("域名、端口及订阅检查",lambda: diagnostics(current())),
                                   "4":("IP 部署的第二域名订阅",lambda: manage_subscription_alias(current())),
                                   "5":("从无域名升级为域名部署",lambda: upgrade_ip_to_domain(current())),
                                   "6":("Cloudflare 动态 IPv4 DDNS（灰云 A 记录）",lambda: ddns_menu(current()))})
                elif selected=="08":
                    choose_action({"1":("端口和 SSH 防护",lambda: port_center(current())),
                                   "2":("严格防火墙试用及安全回退",lambda: strict_guard(current(),verify=smart_trial_health))})
                elif selected=="09": bbr()
                elif selected=="11":
                    choose_action({"1":("创建数据库备份",official_backup),
                                   "2":("恢复数据库",lambda: restore(current())),
                                   "3":("导出受管配置和私钥恢复包",backup_project),
                                   "4":("中断恢复",lambda: recover(current())),
                                   "5":("卸载 ViaZen 系统入口",lambda: cleanup_entry(current())),
                                   "6":("仅安装固定版本 S-UI",install),
                                   "7":("安全跨机恢复受管配置",restore_project),
                                   "8":("REALITY 候选资料：添加、检查、编辑或删除",lambda: reality_candidate_menu(current())),
                                   "9":("预览旧节点场景名称迁移（只读）",lambda: node_name_migration_preview(current()))})
        except (Stop,OSError,ValueError) as exc:
            print(str(exc) if isinstance(exc,Stop) else "无法完成操作。请从状态和诊断查看对应服务。")
        except SessionEnded:
            raise
        except KeyboardInterrupt:
            print("\n当前操作已中断。已发生的更改请从状态或中断恢复核对。")
        except EOFError:
            print()
            return


def choose_action(actions):
    for key,(title,_) in actions.items():
        print(key,title)
    choice=menu_choice("选择操作，0 返回",("0",*actions),0)
    if choice in actions:
        actions[choice][1]()


def recover_entry_upgrade(journal,saved,conf):
    record=private_record(journal,limit=128*1024)
    if record is None:
        raise Stop("升级检查点无法安全读取。已保留现有文件，需核对。")
    data=json.loads(record)
    old,after=data["old"],data["next"]
    original=base64.b64decode(data["config"],validate=True)
    if (not re.fullmatch(r"[a-f0-9]{64}",old) or saved.name!=f"viazen-{old}.sh"
            or saved.is_symlink() or file_sha(saved)!=old or file_sha(SCRIPT) not in (old,after)
            or conf.is_symlink() or file_sha(conf) not in (hashlib.sha256(original).hexdigest(),data["target"])):
        raise Stop("升级检查点与实际文件不一致。已保留现场。")
    atomic(SCRIPT,saved.read_bytes(),0o700)
    atomic(conf,original)
    operation(["nginx","-t","-c",conf],name="核验恢复的 Sub-Store 管理配置")
    action="reload" if active(STORE_ADMIN_SERVICE) else "start"
    operation(["systemctl",action,STORE_ADMIN_SERVICE],name="恢复原 Sub-Store 管理配置")
    journal.unlink()
    print("已恢复原维护入口及 Sub-Store HTTPS 配置。")


def upgrade_admin_config(state,conf):
    if not (entry:=state.get("store_admin")):
        return None
    sub=json.loads(SUBSTATE.read_text())
    if not sub.get("owned") or not active(STORE_ADMIN_SERVICE) or conf.is_symlink():
        raise Stop("Sub-Store HTTPS 入口必须由 ViaZen 管理并健康运行后才能升级。")
    substore_health(sub)
    before=conf.read_bytes()
    domain,p=entry["domain"],entry["port"]
    mode=nginx_http2_mode()
    files=[conf.parent/name for name in ("fullchain.pem","privkey.pem")]
    auth=Path("/etc/viazen-store-auth/users")
    # Preserve the exact registered listener families. An entry upgrade does not change DNS or firewall scope.
    args=(domain,p,entry.get("network"),sub["port"],*files,auth)
    flags={"ipv4":bool(re.search(br"(?m)^\s*listen 0\.0\.0\.0:",before)),
           "ipv6":bool(re.search(br"(?m)^\s*listen \[::\]:",before))}
    desired=store_admin_config(*args,**flags,http2_mode=mode).encode()
    if before==desired:
        return None
    # Match exact prior generation choices, including RC.16.2 without forwarded public Host.
    legacy={*(store_admin_config(*args,**flags,browser_compat=False,share_public_host=forward).encode()
              for forward in (False,True)),
            *(store_admin_config(*args,**flags,http2_mode=h2,no_temp_file=nt,share_file=sf,share_public_host=forward).encode()
              for h2 in ("","listen","directive") for nt in (False,True) for sf in (False,True) for forward in (False,True))}
    if before not in legacy or not all(f.is_file() and not f.is_symlink() for f in (*files,auth)):
        raise Stop("现有 Sub-Store 管理配置含未识别变更。已保留原配置与维护入口。")
    check_store_admin_prereqs("nginx")
    return before,desired,(domain,p,sub,files,auth,mode)


def rollback_share_public_host_config(state,conf):
    """Plan the exact reverse migration for a trusted pre-RC.16.3 target.

    Never edit unknown/custom configs or broaden the registered listener scope.
    Called only under the existing rollback journal/snapshot before the target script.
    """
    entry=state.get("store_admin")
    if not entry or not conf.is_file() or conf.is_symlink():
        return None
    sub=json.loads(SUBSTATE.read_text())
    if not sub.get("owned") or not active(STORE_ADMIN_SERVICE):
        return None
    raw=conf.read_bytes()
    args=(entry["domain"],entry["port"],entry.get("network"),sub["port"],
          conf.parent/"fullchain.pem",conf.parent/"privkey.pem",Path("/etc/viazen-store-auth/users"))
    flags={"ipv4":bool(re.search(br"(?m)^\s*listen 0\.0\.0\.0:",raw)),
           "ipv6":bool(re.search(br"(?m)^\s*listen \[::\]:",raw))}
    for options in ({"browser_compat":False},
                    *({"http2_mode":h2,"no_temp_file":nt,"share_file":sf}
                      for h2 in ("","listen","directive") for nt in (False,True) for sf in (False,True))):
        if raw==store_admin_config(*args,**flags,**options).encode():
            return store_admin_config(*args,**flags,**options,share_public_host=False).encode()
    return None


def plan_aux_nginx_user_upgrades():
    """Find ViaZen-managed aggregate/bridge Nginx configs missing explicit `user www-data;`."""
    plans=[]
    for svc,conf in (("viazen-substore-bridge.service",BASE/"substore-bridge"/"nginx.conf"),
                     ("viazen-aggregate.service",BASE/"aggregate"/"nginx.conf")):
        if not conf.is_file() or conf.is_symlink():
            continue
        raw=conf.read_bytes()
        if raw.startswith(b"pid /run/viazen-") and not re.search(br"(?m)^\s*user\s+",raw):
            plans.append((svc,conf,raw,b"user www-data;\n"+raw))
    return plans


def apply_aux_nginx_user_upgrades(plans):
    """Atomically add `user www-data;` to aggregate/bridge Nginx configs and restart if active."""
    applied=[]
    try:
        for svc,conf,before,after in plans:
            with tempfile.TemporaryDirectory(dir=conf.parent) as work:
                candidate=Path(work)/"nginx.conf"
                atomic(candidate,after)
                operation(["nginx","-t","-c",candidate],name=f"核验 {svc} 配置")
            atomic(conf,after)
            applied.append((svc,conf,before))
            if active(svc):
                operation(["systemctl","restart",svc],name=f"重启 {svc} 统一 Nginx 运行身份")
    except (Stop,OSError,ValueError,KeyboardInterrupt):
        for svc,conf,before in reversed(applied):
            atomic(conf,before)
            if active(svc):
                try:
                    operation(["systemctl","restart",svc],check=False)
                except (Stop,OSError):
                    pass
        raise
    if applied:
        print("已将聚合与桥接 Nginx 运行身份统一为 www-data，消除 /var/lib/nginx/proxy 权限冲突。")
    return applied


def upgrade_guard_nat_preflight(state, *, db_path=None, sockets=None):
    """Before reloading viazen_guard on an IPv6-primary host during upgrade, prevent silent IPv4 NAT breakage."""
    if not (ipv6_enabled(state) and not state.get("address6")):
        return state, False
    nat_cfg = state.get("nat_ipv4") if isinstance(state.get("nat_ipv4"), dict) else {}
    nat_enabled = bool(nat_cfg.get("enabled"))
    confirmed_pure = bool(nat_cfg.get("confirmed_pure_ipv6"))
    actual = read_sui_actual_ports(db_path)
    sock_map = listeners() if sockets is None else sockets
    drifts = check_port_consistency(state, db_path=db_path, sockets=sock_map)
    cur_guard = GUARD.read_text(encoding="utf-8") if (GUARD.is_file() and not GUARD.is_symlink()) else ""
    new_guard = make_guard(state)
    cur_v4_drops = {l.strip() for l in cur_guard.splitlines() if "meta nfproto ipv4" in l and "drop" in l}
    new_v4_drops = {l.strip() for l in new_guard.splitlines() if "meta nfproto ipv4" in l and "drop" in l}
    ipv4_drop_changed = bool(new_v4_drops - cur_v4_drops)
    if not ((not nat_enabled and not confirmed_pure) or drifts or ipv4_drop_changed):
        return state, False
    print("\n[升级安全预检] 检测到主地址为纯 IPv6 的主机即将重载 viazen_guard 防火墙：")
    if nat_enabled:
        print(f"  当前 NAT IPv4 授权：已启用（TCP={nat_cfg.get('tcp', [])}，UDP={nat_cfg.get('udp', [])}）")
    else:
        print("  当前 NAT IPv4 授权：未配置（重载防火墙会在 IPv4 上丢弃受管直连/订阅/面板端口）")
    if actual:
        print(f"  S-UI 实际端口：面板 {actual.get('panel_port')}，订阅 {actual.get('sub_port')}，入站 {actual.get('inbounds') or {}}")
    if drifts:
        print("  检测到 ViaZen 状态与 S-UI 实际端口存在差异：")
        for d in drifts:
            print("    -", d["message"])
    if new_v4_drops:
        print("  待应用的 IPv4 丢弃规则：", " | ".join(sorted(new_v4_drops)))
    if not sys.stdin.isatty() and os.environ.get("VIAZEN_TTY"):
        restore_terminal()
    if not sys.stdin.isatty():
        raise Stop("检测到纯 IPv6 主机存在 NAT IPv4 映射中断风险或 S-UI 端口差异，非交互升级已安全中止，未修改脚本与防火墙。请在交互终端确认授权或先处理端口差异。")
    choice = menu_choice(
        "1 确认本机为纯 IPv6（无需 NAT IPv4 映射），继续升级；2 明确授权 NAT IPv4 映射端口后继续升级；0 安全取消升级",
        range(3),
        0,
    )
    if choice == "0":
        raise Stop("已安全取消升级，未修改脚本、状态与防火墙。")
    updated = json.loads(json.dumps(state))
    if drifts and actual and confirm("检测到 S-UI 实际端口与 ViaZen 状态不一致，是否同步更新 ViaZen 端口记录为 S-UI 实际端口"):
        if actual.get("panel_port"):
            updated["panel_port"] = actual["panel_port"]
        if actual.get("sub_port"):
            updated["sub_port"] = actual["sub_port"]
        if actual.get("panel_path"):
            updated["panel_path"] = actual["panel_path"]
        if actual.get("sub_path"):
            updated["sub_path"] = actual["sub_path"]
        db_inbounds = actual.get("inbounds") or {}
        for tag, item in (updated.get("access") or {}).items():
            if tag in db_inbounds:
                item["port"] = db_inbounds[tag]
                if tag in (updated.get("plan") or {}):
                    updated["plan"][tag] = db_inbounds[tag]
    if choice == "1":
        updated["nat_ipv4"] = {"enabled": False, "confirmed_pure_ipv6": True}
        return updated, True
    sug_tcp, sug_udp = _suggested_nat_ipv4_ports(updated, include_panel=False)
    if actual:
        if actual.get("sub_port") and updated.get("public"):
            sug_tcp = sorted(set(sug_tcp) | {int(actual["sub_port"])})
        db_inb = actual.get("inbounds") or {}
        for tag, item in (updated.get("access") or {}).items():
            if tag in db_inb:
                p_act = int(db_inb[tag])
                if item.get("transport") in ("tcp", "both"):
                    sug_tcp = sorted(set(sug_tcp) | {p_act})
                if item.get("transport") in ("udp", "both"):
                    sug_udp = sorted(set(sug_udp) | {p_act})
    if nat_enabled:
        sug_tcp = sorted(set(sug_tcp) | set(nat_cfg.get("tcp", [])))
        sug_udp = sorted(set(sug_udp) | set(nat_cfg.get("udp", [])))
    tcp_ports, udp_ports = _prompt_nat_ipv4_ports(sug_tcp, sug_udp)
    updated = set_nat_ipv4_compat(updated, enabled=True, tcp_ports=tcp_ports, udp_ports=udp_ports)
    return updated, True


def bp_dev5_entry_only():
    """Known dev.5 to this browser release: verified backup, one atomic write, no services."""
    if not SCRIPT.is_file() or SCRIPT.is_symlink():return False
    incoming=Path(sys.argv[1])
    if not incoming.is_file() or incoming.is_symlink():raise Stop("维护入口源文件无效。")
    previous=SCRIPT.read_bytes();replacement=incoming.read_bytes()
    digest=hashlib.sha256(previous).hexdigest()
    if digest not in ("2fb3e6dfb6b3327df4d39952178e3779b881e5ede370391abf02541a1b0715fd","d614d2834bbf77b7448216e0d451cb9ad65d9ef51f5369f77baec7e89186b152") and previous!=replacement:return False
    # Existing SSH gate, S-UI version pin and state preflight are enforced by caller.
    cfg=current()
    if cfg.get("staged") or cfg.get("admin_locked") or any((BASE/n).exists() or (BASE/n).is_symlink() for n in ("entry-upgrade.json","entry-rollback.json")):raise Stop("发现原维护事务，先恢复后升级。")
    if previous==replacement:
        print("当前维护入口已是这份候选；所有运行中服务不变。");return True
    for obj in (SCRIPT.parent,SCRIPT,incoming):
        if obj.is_symlink() or obj.stat().st_uid!=0 or obj.stat().st_mode&0o022:raise Stop("入口或目录权限不可信；未写入。")
    if not replacement.startswith(b"#!/usr/bin/env bash\n# ViaZen V2.0.2 Ultimate RC.16.7-dev.6.1 |"):raise Stop("候选入口标识不符。")
    backup=SCRIPT.with_name("viazen-"+digest+".sh")
    if backup.is_symlink() or backup.exists() and (not backup.is_file() or backup.stat().st_uid!=0 or backup.stat().st_mode&0o022 or backup.read_bytes()!=previous):raise Stop("回退入口异常；停止。")
    if not backup.exists():atomic(backup,previous,0o700)
    if backup.read_bytes()!=previous or SCRIPT.read_bytes()!=previous:raise Stop("入口已改变，未更新。")
    atomic(SCRIPT,replacement,0o700)
    if SCRIPT.read_bytes()!=replacement:
        atomic(SCRIPT,previous,0o700);raise Stop("入口回读失败；已恢复 dev.5。")
    print("仅升级 ViaZen 维护入口，原 VPN、订阅、原代理连接与运行引擎不变。回退文件：",backup)
    return True

def upgrade_entry():
    require_root()
    if bp_paths("ssh")[0].exists() or bp_paths("ssh")[1].exists():raise Stop("检测到独立浏览器 SSH；先使用原维护入口停用并移除，再进行升级。管理 SSH 不受影响。")
    browser_runtime_state,_=bp_runtime_status()
    state=current()
    verify_sui_version()
    if bp_dev5_entry_only():return
    if not SCRIPT.is_file() or SCRIPT.is_symlink():
        raise Stop("未发现可升级的 ViaZen 系统入口。")
    legacy = FEDSTATE.is_file() and json.loads(FEDSTATE.read_text()).get("schema") == 1
    if FEDSTATE.is_file() and not legacy:
        fed_load()
    rb_journal=BASE/"entry-rollback.json"
    if rb_journal.exists() or rb_journal.is_symlink():
        recover_entry_rollback(rb_journal,BASE/"entry-rollback")
    journal=BASE/"entry-upgrade.json"
    conf=BASE/"substore-admin"/"nginx.conf"
    if journal.exists() or journal.is_symlink():
        raw=private_record(journal,limit=128*1024)
        if raw is None or not re.fullmatch(r"[a-f0-9]{64}",str(old_key:=json.loads(raw).get("old"))):
            raise Stop("升级检查点不完整。已保留现场。")
        recover_entry_upgrade(journal,SCRIPT.with_name(f"viazen-{old_key}.sh"),conf)
    old=SCRIPT.read_bytes()
    new=Path(sys.argv[1]).resolve().read_bytes()
    change=upgrade_admin_config(state,conf) if (not state.get("staged") and not state.get("admin_locked")) else None
    aux_plans=plan_aux_nginx_user_upgrades() if (not state.get("staged") and not state.get("admin_locked")) else []
    agg_refresh_cols=[]
    if not state.get("staged") and not state.get("admin_locked") and SUBSTATE.is_file() and active("viazen-aggregate.service"):
        sub_agg=json.loads(SUBSTATE.read_text())
        pub_agg=sub_agg.get("publication") or {}
        agg_conf_path=BASE/"aggregate"/"nginx.conf"
        enabled_cols=[c for c,rec in (pub_agg.get("collections") or {}).items() if rec.get("enabled")]
        if sub_agg.get("owned") and enabled_cols and agg_conf_path.is_file():
            agg_conf_bytes = agg_conf_path.read_bytes()
            needs_agg = (
                b"shadowrocket-conf" not in agg_conf_bytes
                or b'ViaZen subscription-metadata-v1' not in agg_conf_bytes
                or b'add_header Content-Disposition' not in agg_conf_bytes
                or b"/mihomo-standard" not in agg_conf_bytes
                or b"/mihomo-chain" not in agg_conf_bytes
                or MIHOMO_ROUTER_FILE.encode("ascii") not in agg_conf_bytes
            )
            if not needs_agg:
                pdir = aggregate_profiles_dir()
                for c in enabled_cols:
                    prof = pdir / f"{c}-mihomo.yaml"
                    prof_std = pdir / f"{c}-mihomo-standard.yaml"
                    prof_chn = pdir / f"{c}-mihomo-chain.yaml"
                    if not prof_std.is_file() or not prof_chn.is_file():
                        needs_agg = True
                        break
                    std_bytes = prof_std.read_bytes()
                    chn_bytes = prof_chn.read_bytes()
                    ver_marker = EMBEDDED_MIHOMO_RULES_VERSION.encode("utf-8")
                    if (
                        ver_marker not in std_bytes
                        or ver_marker not in chn_bytes
                        or CHAIN_COPY_AB_RE.encode("utf-8") in chn_bytes
                        or "RULE-SET,cn-ip,国内网站,no-resolve".encode("utf-8") in std_bytes
                    ):
                        needs_agg = True
                        break
                    if prof.is_file():
                        prof_bytes = prof.read_bytes()
                        if (
                            b"->|=>" not in prof_bytes
                            or b"direct-nameserver:" not in prof_bytes
                            or b"Google FCM" not in prof_bytes
                            or b"empty-fallback: REJECT" not in prof_bytes
                            or "剩余流量".encode("utf-8") not in prof_bytes
                            or "中转前置".encode("utf-8") in prof_bytes
                            or ver_marker not in prof_bytes
                        ):
                            needs_agg = True
                            break
            if not needs_agg:
                try:
                    files_resp=SubStore(sub_agg).call("/api/files")
                    if isinstance(files_resp,list):
                        agg_files={row.get("name"):row for row in files_resp if isinstance(row,dict) and row.get("name")}
                        sb_row=agg_files.get(SINGBOX_ROUTER_FILE)
                        mh_row=agg_files.get(MIHOMO_ROUTER_FILE)
                        sb_content=next((op.get("args",{}).get("content") for op in (sb_row or {}).get("process",[]) if op.get("type")=="Script Operator"),None)
                        mh_content=next((op.get("args",{}).get("content") for op in (mh_row or {}).get("process",[]) if op.get("type")=="Script Operator"),None)
                        if sb_content!=build_singbox_router_script() or mh_content!=build_mihomo_router_script():
                            needs_agg=True
                except (Stop,OSError,ValueError,TypeError,http.client.HTTPException):
                    pass
            if needs_agg:
                agg_refresh_cols=enabled_cols
    guard_needs_refresh=False
    substore_guard_needs_refresh=False
    if not state.get("staged") and not state.get("admin_locked"):
        if GUARD.is_file() and not GUARD.is_symlink() and active("viazen-guard.service"):
            try:
                if GUARD.read_text(encoding="utf-8") != make_guard(state):
                    guard_needs_refresh=True
            except (KeyError,OSError,ValueError):
                pass
        srules=BASE/"substore.nft"
        if srules.is_file() and not srules.is_symlink() and active("viazen-substore-guard.service"):
            try:
                uid_sub=pwd.getpwnam(SUBACCOUNT).pw_uid
                cur_sr=srules.read_text(encoding="utf-8")
                if any(rule not in cur_sr for rule in egress_dns_rules(uid_sub)):
                    substore_guard_needs_refresh=True
            except (KeyError,OSError,ValueError):
                pass
    share_bundle_needs_update=False
    if not state.get("staged") and not state.get("admin_locked") and SUBSTATE.is_file() and active("viazen-substore.service"):
        sub_chk=json.loads(SUBSTATE.read_text())
        live_b=SUBROOT/"sub-store.bundle.js"
        orig_b=SUBROOT/"sub-store.upstream.js"
        if sub_chk.get("owned") and live_b.is_file() and not live_b.is_symlink():
            try:
                up_b=orig_b.read_bytes() if orig_b.is_file() else live_b.read_bytes()
                if live_b.read_bytes()!=substore_share_bundle(up_b):
                    share_bundle_needs_update=True
            except (Stop,OSError):
                pass
    if state.get("staged") or state.get("admin_locked"):
        raise Stop("当前部署存在待恢复的事务，恢复后再升级维护入口。")
    state_changed=False
    if guard_needs_refresh:
        state, state_changed = upgrade_guard_nat_preflight(state)
    if (new==old and change is None and not aux_plans and not agg_refresh_cols
            and not share_bundle_needs_update and not guard_needs_refresh
            and not substore_guard_needs_refresh and not state_changed and not legacy and browser_runtime_state!="legacy"):
        print("当前版本已安装。")
        return
    oldhash=hashlib.sha256(old).hexdigest()
    saved=SCRIPT.with_name("viazen-"+oldhash+".sh")
    if saved.exists() and (saved.is_symlink() or saved.read_bytes()!=old):
        raise Stop("已有回退入口与当前文件不符。")
    if not saved.exists():
        atomic(saved,old,0o700)
    srules=BASE/"substore.nft"
    old_state_bytes=STATE.read_bytes() if (state_changed and STATE.is_file() and not STATE.is_symlink()) else None
    guard_snap=_snapshot_nft_state(GUARD, "viazen_guard") if guard_needs_refresh else None
    substore_snap=_snapshot_nft_state(srules, "viazen_substore") if substore_guard_needs_refresh else None
    aux_applied=[]
    guard_applied=False
    substore_guard_applied=False
    state_written=False
    script_written=False
    share_bundle_old=None
    try:
        if aux_plans:
            aux_applied=apply_aux_nginx_user_upgrades(aux_plans)
        if guard_needs_refresh:
            refresh_guard(state)
            guard_applied=True
            print("已同步更新 viazen_guard 防火墙规则（含系统可信 DNS 最小放行）。")
        if state_changed:
            save(state)
            state_written=True
        if substore_guard_needs_refresh:
            if refresh_substore_guard():
                substore_guard_applied=True
                print("已同步更新 viazen_substore 出口保护规则（含系统可信 DNS 最小放行）。")
        if change:
            before,target,(domain,p,sub,(chain,key),auth,mode)=change
            auth_before=file_sha(auth)
            with tempfile.TemporaryDirectory(dir=conf.parent) as work:
                candidate=Path(work)/"nginx.conf"
                atomic(candidate,target)
                operation(["nginx","-t","-c",candidate],name="核验 Sub-Store HTTPS 兼容配置")
            atomic(journal,json.dumps({"old":oldhash,"next":hashlib.sha256(new).hexdigest(),
                                      "config":base64.b64encode(before).decode(),
                                      "target":hashlib.sha256(target).hexdigest()}))
            with store_share_runtime(sub):
                atomic(conf,target)
                operation(["systemctl","reload",STORE_ADMIN_SERVICE])
                for attempt in range(12):
                    try:
                        store_admin_https_probe(domain,p,sub,nginx="nginx",chain=chain,key=key,positive_share=False)
                        if mode and store_admin_alpn(domain,p)!="h2":
                            raise Stop("Sub-Store HTTPS 未使用已配置的 HTTP/2。")
                        break
                    except (Stop,OSError,http.client.HTTPException):
                        if attempt==11:
                            raise
                        time.sleep(.25)
                if file_sha(auth)!=auth_before:
                    raise Stop("Sub-Store HTTPS 认证文件校验失败。")
                atomic(SCRIPT,new,0o700)
                script_written=True
            journal.unlink()
            print("Sub-Store HTTPS 兼容配置与 /share/file/ 分享路由已自动重载并核验。")
        else:
            if share_bundle_needs_update:
                sub_up=json.loads(SUBSTATE.read_text())
                live_b=SUBROOT/"sub-store.bundle.js"
                if live_b.is_file() and not live_b.is_symlink():
                    share_bundle_old=live_b.read_bytes()
                with store_share_runtime(sub_up):
                    pass
                print("已更新 Sub-Store 分享路由补丁（Clash Verge 官方分享链接自带完整分流规则）。")
            atomic(SCRIPT,new,0o700)
            script_written=True
        if agg_refresh_cols:
            sub_agg=json.loads(SUBSTATE.read_text())
            substore_publish(sub_agg,SubStore(sub_agg),batch={"publish":agg_refresh_cols})
            print("已自动升级正式聚合订阅（含 Mihomo/sing-box/Shadowrocket 完整分流规则），原有链接与密钥保持不变。")
        elif SUBSTATE.is_file() and active("viazen-substore.service"):
            sub_cur=json.loads(SUBSTATE.read_text())
            if sub_cur.get("owned") and SUBDATA.is_dir():
                sync_share_mihomo_variant((sub_cur.get("publication") or {}).get("mihomo_variant") or sub_cur.get("mihomo_variant") or "standard")
        if legacy:
            restore_terminal()
            fed_retire_legacy()
        elif FEDSTATE.is_file() and active(FED_SERVICE):
            operation(["systemctl","restart",FED_SERVICE],name="重启联合同步守护服务")
        if browser_runtime_state=="legacy":bp_upgrade_runtime()
    except (Stop,OSError,ValueError,http.client.HTTPException,KeyboardInterrupt,EOFError,subprocess.SubprocessError) as primary_exc:
        rb_errors=[]
        try:
            if journal.exists():
                recover_entry_upgrade(journal,saved,conf)
            elif script_written:
                atomic(SCRIPT,old,0o700)
        except (Stop,OSError,ValueError) as exc:
            rb_errors.append(f"维护脚本回滚失败：{exc}")
        if state_written and old_state_bytes is not None:
            try:
                atomic(STATE,old_state_bytes,0o600)
            except (Stop,OSError) as exc:
                rb_errors.append(f"状态文件回滚失败：{exc}")
        if share_bundle_old is not None:
            try:
                atomic(SUBROOT/"sub-store.bundle.js",share_bundle_old,0o644)
                if active("viazen-substore.service"):
                    operation(["systemctl","restart","viazen-substore.service"],check=False)
            except (Stop,OSError) as exc:
                rb_errors.append(f"Sub-Store 补丁回滚失败：{exc}")
        if substore_guard_applied and substore_snap is not None:
            try:
                _rollback_nft_state(srules, "viazen_substore", substore_snap, context="维护入口升级")
            except Stop as exc:
                rb_errors.append(str(exc))
        if guard_applied and guard_snap is not None:
            try:
                _rollback_nft_state(GUARD, "viazen_guard", guard_snap, context="维护入口升级")
            except Stop as exc:
                rb_errors.append(str(exc))
        for svc,aconf,before in reversed(aux_applied):
            try:
                atomic(aconf,before)
                if active(svc):
                    operation(["systemctl","restart",svc],check=False)
            except (Stop,OSError) as exc:
                rb_errors.append(f"{svc} Nginx 配置回滚失败：{exc}")
        if FEDSTATE.is_file() and not legacy and active(FED_SERVICE):
            try:
                operation(["systemctl","restart",FED_SERVICE],check=False)
            except (Stop,OSError) as exc:
                rb_errors.append(f"联合守护服务恢复重启失败：{exc}")
        if rb_errors:
            print("[严重告警] 维护入口升级失败且回滚存在未完成项：" + "；".join(rb_errors), file=sys.stderr)
            raise Stop(f"升级失败（{primary_exc}），且回滚报警：{'；'.join(rb_errors)}") from primary_exc
        raise
    print("已替换 ViaZen 维护入口。回退文件",saved)


def file_sha(path):
    with path.open("rb") as stream:
        return sha256_stream(stream).hexdigest()


def database_integrity(path):
    try:
        with contextlib.closing(sqlite3.connect(path.as_uri()+"?mode=ro",uri=True)) as db:
            if db.execute("PRAGMA quick_check").fetchall()!=[("ok",)]:
                raise Stop("数据库完整性检查未通过。")
    except sqlite3.Error:
        raise Stop("无法验证官方 SQLite 数据库。") from None


def storage_backup(folder):
    existing=DB/"s-ui.db"
    if not existing.is_file() or existing.is_symlink():
        raise Stop("未发现符合预期的官方数据库。")
    copied=folder/"old.db"
    try:
        with contextlib.closing(sqlite3.connect(existing.as_uri()+"?mode=ro",uri=True)) as src, \
             contextlib.closing(sqlite3.connect(copied)) as dest:
            src.backup(dest)
    except sqlite3.Error:
        raise Stop("无法创建兼容的旧版数据库快照。") from None
    database_integrity(copied)


def sui_probe(state,versions):
    for attempt in range(25):
        try:
            if not active("s-ui.service") or sui_versions()!=versions:
                raise Stop("S-UI 服务版本不一致。")
            if state.get("native_admin"):
                check_native_dashboard(state)
            else:
                with socket.create_connection(("127.0.0.1",state["panel_port"]),timeout=3):
                    pass
            if state.get("public"):
                subscription(state,state["client_name"])
                subscription(state,"viazen-invalid-upgrade-probe",reject=True)
            return
        except (Stop,OSError,ValueError):
            if attempt==24:
                raise Stop("S-UI、管理端口或已有订阅未通过升级复验。") from None
            time.sleep(.4)


def sui_recovery_folder():
    directory=BASE/"backups"
    pointer=directory/"upstream-rollback"
    if pointer.exists():
        generation=pointer.read_text().strip()
        if not re.fullmatch(r"s-ui-1\.6\.8-to-1\.6\.9-[a-f0-9]{20}",generation):
            raise Stop("上游回滚检查点标识无效。")
        return directory/generation
    return directory/"s-ui-1.6.8-to-1.6.9"


def restore_sui_generation(state,folder):
    marker=folder/"generation.json"
    record=json.loads(marker.read_text())
    for key in ("old.db","sui","entry.sh","state.json"):
        path=folder/key
        if path.is_symlink() or file_sha(path)!=record[key]:
            raise Stop("旧版回滚文件完整性核对失败。")
    database_integrity(folder/"old.db")
    if state!=json.loads((folder/"state.json").read_text()):
        raise Stop("ViaZen 管理状态已变更，需核对升级后的入口和设置，再恢复旧检查点。")
    if sui_versions(folder/"sui")!=OLD_SUI:
        raise Stop("旧版回滚程序版本不一致。")
    operation(["systemctl","stop","s-ui.service"])
    account=pwd.getpwnam(ACCOUNT)
    for sidecar in ("s-ui.db-wal","s-ui.db-shm","s-ui.db-journal"):
        (DB/sidecar).unlink(missing_ok=True)
    db=DB/"s-ui.db"
    atomic(db,(folder/"old.db").read_bytes())
    os.chown(db,account.pw_uid,account.pw_gid)
    atomic(BIN,(folder/"sui").read_bytes(),0o755)
    atomic(SCRIPT,(folder/"entry.sh").read_bytes(),0o700)
    atomic(BIN.parent/".viazen","S-UI "+OLD_SUI[0]+"\n")
    operation(["systemctl","start","s-ui.service"])
    sui_probe(state,OLD_SUI)
    print("已回退 S-UI 及兼容数据库。")


def upgrade_sui(state,*,archive_path=None):
    if sui_versions()!=OLD_SUI or state.get("staged") or state.get("admin_locked"):
        raise Stop("当前状态无法从固定旧版升级。")
    sui_probe(state,OLD_SUI)
    with tempfile.TemporaryDirectory(dir=BASE) as directory:
        work=Path(directory)
        if archive_path is not None and (not archive_path.is_file() or archive_path.is_symlink()
                or not 0<archive_path.stat().st_size<=180*1024**2 or file_sha(archive_path)!=SUI_SHA256):
            raise Stop("S-UI 离线发行包的大小或 SHA-256 与固定版本不符。")
        candidate=unpack_sui(archive_path or fetch_sui(),work)
        operation(["systemctl","stop","s-ui.service"])
        recorded=False
        try:
            storage_backup(work)
            hashes={"old.db":file_sha(work/"old.db"),"sui":file_sha(BIN),"entry.sh":file_sha(SCRIPT)}
            state_data=json.dumps(state,sort_keys=True)
            generation=hashlib.sha256(json.dumps(hashes,sort_keys=True).encode()+state_data.encode()).hexdigest()[:20]
            root=BASE/"backups"/("s-ui-1.6.8-to-1.6.9-"+generation)
            if root.exists():
                old=json.loads((root/"generation.json").read_text())
                if any(old.get(key)!=value or file_sha(root/key)!=value for key,value in hashes.items()) or file_sha(root/"state.json")!=old.get("state.json") or json.loads((root/"state.json").read_text())!=state:
                    raise Stop("既有回滚检查点与当前数据不同，已保留该检查点。")
                print("复用已验证的 1.6.8 回滚检查点。")
            else:
                root.mkdir(parents=True,mode=0o700)
                atomic(root/"sui",BIN.read_bytes(),0o700)
                atomic(root/"entry.sh",SCRIPT.read_bytes(),0o700)
                atomic(root/"state.json",state_data)
                (work/"old.db").chmod(0o600)
                (work/"old.db").replace(root/"old.db")
                hashes["state.json"]=file_sha(root/"state.json")
                atomic(root/"generation.json",json.dumps(hashes))
            atomic(root.parent/"upstream-rollback",root.name+"\n")
            recorded=True
            atomic(BIN,candidate.read_bytes(),0o755)
            as_sui("migrate",name="官方数据库迁移")
            database_integrity(DB/"s-ui.db")
            operation(["systemctl","start","s-ui.service"])
            sui_probe(state,(SUI_VERSION,CORE_VERSION))
            atomic(BIN.parent/".viazen","S-UI "+SUI_VERSION+"\n")
            upgrade_entry()
        except (Stop,OSError,ValueError,KeyboardInterrupt):
            if recorded:
                restore_sui_generation(state,root)
            else:
                operation(["systemctl","start","s-ui.service"],check=False)
            raise
    print("S-UI",SUI_VERSION,"与 sing-box",CORE_VERSION,"已通过升级复验。回滚目录",root)


def upgrade(archive_path=None):
    require_root()
    restore_terminal()
    with shell_lock():
        state=current()
        if state.get("staged") or state.get("admin_locked") or state.get("phase")=="安装准备":
            raise Stop("现有部署有待恢复的事务，请先按原版本完成恢复。")
        for unit in ("s-ui.service","viazen-guard.service"):
            if not active(unit):
                raise Stop(unit+" 未运行，请先恢复现有部署。")
        if state.get("public"):
            probe_state = state
            actual_ports = read_sui_actual_ports()
            if actual_ports.get("sub_port") and actual_ports["sub_port"] != state.get("sub_port"):
                print(f"[提示] 检测到 S-UI 实际订阅端口为 {actual_ports['sub_port']}（ViaZen 记录为 {state.get('sub_port')}），先按实际端口复查订阅，随后进入升级安全预检。")
                probe_state = {**state, "sub_port": actual_ports["sub_port"]}
                if actual_ports.get("sub_path"):
                    probe_state["sub_path"] = actual_ports["sub_path"]
            subscription(probe_state, probe_state["client_name"])
        if sui_versions()==OLD_SUI:
            if not confirm("升级固定版 S-UI 和内置核心。面板及代理服务会短暂重启"):
                return
            upgrade_sui(state,archive_path=archive_path)
        else:
            upgrade_entry()
        print("维护入口已就绪。既有节点未作纠错；可从菜单 07 → 3 检查入站与订阅一致性。")
    main_menu()


def _extract_viazen_py_source(script_path):
    text=Path(script_path).read_text(encoding="utf-8")
    marker="<<'PY'\n"
    if marker not in text or "\nPY" not in text:
        raise Stop("目标脚本不包含有效的 ViaZen Python 载荷，未修改当前入口。")
    py_code=text.split(marker,1)[1].rsplit("\nPY",1)[0]
    compile(py_code,str(script_path),"exec")
    if "def upgrade_entry(" not in py_code:
        raise Stop("目标脚本缺少 upgrade_entry 入口，未修改当前入口。")
    return py_code


TRUSTED_ROLLBACK_ENTRIES={
    "d614d2834bbf77b7448216e0d451cb9ad65d9ef51f5369f77baec7e89186b152":"v2.0.2-rc.16.7-dev.6-v11-rc4.2",
    "2fb3e6dfb6b3327df4d39952178e3779b881e5ede370391abf02541a1b0715fd":"v2.0.2-rc.16.7-dev.5-v11-rc4.2",
    "480bb46ebe0e7fd0bdc7849914c026cfaf0cedfe93c0558f38743d24bb3b73ff":"v2.0.2-rc.16.7-dev.4-v11-rc4.2",
    "c9405bcb45f6a6119f69ecbd3b23fd11e0505dfeb221ba02fba5b964bbc9ae50":"v2.0.2-rc.16.7-dev.3-v11-rc4.2",
    'ec8fe53b0b7d9cb4f0e887e54154779282e509fb24d3a44258102e93aa7c6c34':'v2.0.2-rc.16.7-dev.2',
    '7cdb74ed3bacb7645b7bf4e67a8b1c022c33bd87e3cba82cce85d2353c3d55ee':'v2.0.2-rc.16.7-dev.1',
    '3bcd775276829a0192ad5a34a862ac46933f7fb0ebd6f2838baa9cc18ee70d94':'v2.0.2-rc.16.6-dev.1',
    '58473a6e9ed0e918c50dee9312fdc9bd3d8204532baa74966f7bea13f684e23b':'v2.0.2-rc.16.5-v11-rc4.2',
    "decb8253260993f271d38a36c8b8275fdf0ae19bd2fdbb5a4a90dc6c295112f0":"v2.0.2-rc.16.4-v11-rc4.2",
    "5d8ee5e38b842752cdfe54554fb3931e7478d2265d0cb0ce54ea2b5a969eea7c":"v2.0.2-rc.16.3-v11-rc4.2",
    "6c94d106ef0b0fae7235e26667059a744e530260a90db5947adbd484b072fc52":"v2.0.2-rc.16.2-v11-rc4.2",
    "0ff27ac1491bfd3025613a418e3146d6578f701e42fcd9d5386ee5eaea85fdc3":"v2.0.2-rc.16.1-v11-rc4.2",
    "35d8302e24b3d341afa59957b934fba389e5555c52d69939841ad5c8674ba5ec":"v2.0.2-rc.16-v11-rc4.2",
    "0ce993f6cbb0adeaacf96ac59e7c219fa7859921751ce605531f48df2e80e48e":"v2.0.2-rc.14",
    "98c732123c82f78fb5d71f8875c21aeb51e6fe406624c005db475c72735b23a9":"v2.0.2-rc.15",
    "fc65aaf26e1d2eec818960f42566933494988e8c2875b68416ea4841c1eddfa4":"v2.0.2-rc.16 (V1.0.0-RC1)",
    "87900bfe8caa631aba9a18601e98250c5fcbdc7eb4803c8cf7ea03cd54bbb391":"v2.0.2-rc.16 (V1.1.0-RC3)",
    "83450e9e2fcc2a0c141771d4287fccdda74c07f3e9fe85fdbe3d426df797fad9":"v2.0.2-rc.16 (V1.1.0-RC4)",
    "2c37a160a62745dc34314b05c3ee7363a905cf957ed5ce130589e56d84f329b5":"v2.0.2-rc.16-order1",
    "47b8f3144bb06e6a0cfdafb77eccbfc6dc305c33b53c16ae705c7b7efb422f48":"v2.0.2-rc.16-cnname1",
}


def _snapshot_file_entry(snap_dir,key,path):
    p=Path(path)
    if p.is_symlink():
        raise Stop(f"事务快照拒绝处理符号链接：{p}")
    if not p.is_file():
        return {"path":str(p),"exists":False}
    st=p.stat()
    data=p.read_bytes()
    blob_name=f"{key}.bin"
    atomic(snap_dir/blob_name,data,0o600)
    return {
        "path":str(p),
        "exists":True,
        "blob":blob_name,
        "mode":st.st_mode&0o777,
        "uid":st.st_uid,
        "gid":st.st_gid,
        "sha256":hashlib.sha256(data).hexdigest(),
    }


def _restore_file_entry(snap_dir,entry):
    p=Path(entry["path"])
    if not entry.get("exists"):
        p.unlink(missing_ok=True)
        return
    blob_path=snap_dir/entry["blob"]
    if not blob_path.is_file() or blob_path.is_symlink():
        raise Stop(f"缺少回滚快照文件：{blob_path}")
    data=blob_path.read_bytes()
    if hashlib.sha256(data).hexdigest()!=entry["sha256"]:
        raise Stop(f"回滚快照校验失败：{p}")
    atomic(p,data,entry["mode"])
    if os.geteuid()==0:
        os.chown(p,entry["uid"],entry["gid"])
    os.chmod(p,entry["mode"])


def _verify_post_rollback_health(snap_meta):
    nginx=shutil.which("nginx")
    if nginx:
        for conf_path in (BASE/"substore-admin"/"nginx.conf",BASE/"aggregate"/"nginx.conf"):
            if conf_path.is_file():
                operation([nginx,"-t","-c",conf_path],name=f"核验 {conf_path.parent.name} Nginx 配置")
    for svc,was_active in (snap_meta.get("services") or {}).items():
        if was_active and not active(svc):
            raise Stop(f"服务 {svc} 未处于预期运行状态。")
    if (snap_meta.get("services") or {}).get("viazen-aggregate.service") and SUBSTATE.is_file():
        sub_chk=json.loads(SUBSTATE.read_text())
        pub=sub_chk.get("publication") or {}
        dom=pub.get("domain")
        port_n=pub.get("port")
        cols=pub.get("collections") or {}
        if sub_chk.get("owned") and dom and port_n:
            for col_name,rec in cols.items():
                if isinstance(rec,dict) and rec.get("enabled") and rec.get("secret"):
                    sec=rec["secret"]
                    for suffix in ("uri","mihomo"):
                        st_code=None
                        last_exc=None
                        for attempt in range(15):
                            try:
                                st_code,_,_=_store_admin_raw_request(dom,port_n,"GET",f"/{sec}/{suffix}")
                                if st_code not in (502,503,504) or attempt==14:
                                    break
                            except (OSError,http.client.HTTPException) as exc:
                                last_exc=exc
                            if attempt<14:
                                time.sleep(0.25)
                        if st_code is None:
                            raise last_exc
                        if st_code!=200:
                            raise Stop(f"恢复后聚合订阅 /{suffix} 响应异常（HTTP {st_code}）。")


def _fsync_dir(path):
    try:
        fd=os.open(path,os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
    except OSError:
        pass


def _cleanup_rollback_transaction(journal,snap_dir):
    journal.unlink(missing_ok=True)
    _fsync_dir(journal.parent)
    shutil.rmtree(snap_dir,ignore_errors=True)
    _fsync_dir(snap_dir.parent)


def recover_entry_rollback(journal=None,snap_dir=None):
    journal=journal or (BASE/"entry-rollback.json")
    snap_dir=snap_dir or (BASE/"entry-rollback")
    raw=private_record(journal,limit=2*1024*1024)
    if raw is None:
        raise Stop(f"回退事务记录无法安全读取，已保留快照 {snap_dir} 供人工核查。")
    try:
        snap_meta=json.loads(raw)
    except ValueError as exc:
        raise Stop(f"回退事务记录格式损坏：{exc}，已保留快照 {snap_dir}。") from exc
    if not snap_dir.is_dir() or snap_dir.is_symlink():
        raise Stop("缺少回退事务快照目录，无法自动恢复。")
    rb_errors=[]
    for entry in (snap_meta.get("files") or []):
        try:
            _restore_file_entry(snap_dir,entry)
        except (Stop,OSError,ValueError) as exc:
            rb_errors.append(str(exc))
    pdir=aggregate_profiles_dir()
    prof_meta=snap_meta.get("profiles") or {}
    if prof_meta.get("exists"):
        try:
            pdir.mkdir(mode=0o750,parents=True,exist_ok=True)
            expected_names={Path(e["path"]).name for e in prof_meta.get("entries",[])}
            for existing in list(pdir.iterdir()):
                if existing.name not in expected_names and (existing.is_file() or existing.is_symlink()):
                    existing.unlink(missing_ok=True)
            for entry in prof_meta.get("entries",[]):
                _restore_file_entry(snap_dir,entry)
        except (Stop,OSError,ValueError) as exc:
            rb_errors.append(f"聚合规则成品恢复失败：{exc}")
    elif pdir.is_dir():
        try:
            for existing in list(pdir.iterdir()):
                if existing.is_file() or existing.is_symlink():
                    existing.unlink(missing_ok=True)
        except OSError as exc:
            rb_errors.append(f"清理新增规则成品失败：{exc}")
    services=snap_meta.get("services") or {}
    if "viazen-substore.service" in services:
        try:
            if services["viazen-substore.service"]:
                operation(["systemctl","restart","viazen-substore.service"])
                if SUBSTATE.is_file():
                    sub_rb=json.loads(SUBSTATE.read_text())
                    if sub_rb.get("owned"):
                        rb_api=SubStore(sub_rb)
                        rb_api.wait_until_ready()
                        if snap_meta.get("router_files") is not None:
                            _restore_router_files(rb_api,snap_meta["router_files"])
            else:
                operation(["systemctl","stop","viazen-substore.service"],check=False)
        except (Stop,OSError,ValueError,http.client.HTTPException) as exc:
            rb_errors.append(f"Sub-Store 服务或路由恢复失败：{exc}")
    for svc in ("viazen-substore-admin.service","viazen-aggregate.service","viazen-guard.service","viazen-substore-guard.service",FED_SERVICE):
        if svc not in services:
            continue
        try:
            if services[svc]:
                operation(["systemctl","restart",svc])
            else:
                operation(["systemctl","stop",svc],check=False)
        except (Stop,OSError) as exc:
            rb_errors.append(f"服务 {svc} 恢复失败：{exc}")
    if not rb_errors:
        try:
            _verify_post_rollback_health(snap_meta)
        except (Stop,OSError,ValueError,http.client.HTTPException) as exc:
            rb_errors.append(f"恢复后健康复查失败：{exc}")
    if rb_errors:
        raise Stop(f"回退事务恢复未完全成功：{'；'.join(rb_errors)}。事务快照已保留于 {snap_dir}，排除故障后重新运行 rollback-entry 或 upgrade-entry 将继续恢复。")
    if not snap_meta.get("had_upgrade_journal"):
        (BASE/"entry-upgrade.json").unlink(missing_ok=True)
    _cleanup_rollback_transaction(journal,snap_dir)
    print("已完整恢复回退前状态并通过配置、服务及订阅核验。")


def rollback_entry(target_path):
    require_root()
    if any(bp_paths(mode)[0].exists() or bp_paths(mode)[1].exists() for mode in BP_MODES):raise Stop('回退维护入口前，请先在菜单 14 移除所有独立浏览器代理，以免旧版无法管理服务。')
    if (bp_dns_pending().exists() or bp_dns_pending().is_symlink() or
            any((UNITS/n).exists() or (UNITS/n).is_symlink() for n in (BP_DNS_TIMER,BP_DNS_SERVICE))):
        raise Stop("独立浏览器 DNS 仍有待处理事务或定时任务，先在菜单 14 → 1 检查、移除或安全恢复再回退。")

    if STATE.is_file() and json.loads(STATE.read_text()).get("fed_nat"):
        raise Stop("NAT 联邦入口仍在使用/等待成员确认。先通过 05→14→11 退役再回退，以免旧版丢失保护与签名迁移。")
    rb_journal=BASE/"entry-rollback.json"
    rb_snap_dir=BASE/"entry-rollback"
    if rb_journal.exists() or rb_journal.is_symlink():
        recover_entry_rollback(rb_journal,rb_snap_dir)
        return
    if rb_snap_dir.exists() or rb_snap_dir.is_symlink():
        if rb_snap_dir.is_symlink():
            rb_snap_dir.unlink(missing_ok=True)
        else:
            shutil.rmtree(rb_snap_dir,ignore_errors=True)
    up_journal=BASE/"entry-upgrade.json"
    if up_journal.exists() or up_journal.is_symlink():
        raise Stop("检测到未完成的升级检查点，请先运行 upgrade-entry 完成恢复。")
    raw_target=Path(target_path)
    try:
        fd=os.open(raw_target,os.O_RDONLY|os.O_NOFOLLOW)
    except OSError as exc:
        raise Stop("未找到可用的回退脚本（/usr/local/lib/viazen/viazen-<旧版SHA256>.sh 仅在本机曾安装过对应版本时自动保留；若本机无该文件，请先从官方发布重新下载并校验 SHA-256，以 root 属主和 0700 权限保存后再执行回退；不可为符号链接）。") from exc
    with os.fdopen(fd,"rb") as stream:
        st=os.fstat(stream.fileno())
        if (st.st_mode&0o170000)!=0o100000:
            raise Stop("回退目标必须是普通文件。")
        if os.geteuid()==0 and st.st_uid!=0:
            raise Stop("回退脚本必须由 root 拥有，已拒绝执行。")
        if st.st_mode&0o022:
            raise Stop("回退脚本权限不安全（允许组或其他用户写入），已拒绝执行。")
        if st.st_size<=0 or st.st_size>8*1024*1024:
            raise Stop("回退脚本大小异常，已拒绝执行。")
        if SCRIPT.exists() and raw_target.resolve()==SCRIPT.resolve():
            raise Stop("目标回退脚本不能是当前在用入口文件本身。")
        target_bytes=stream.read()
    target_sha=hashlib.sha256(target_bytes).hexdigest()
    target_label=TRUSTED_ROLLBACK_ENTRIES.get(target_sha)
    if not target_label:
        raise Stop(f"目标回退脚本 SHA-256（{target_sha}）不在 ViaZen 可信历史版本清单中，已拒绝执行。")
    live_bundle=SUBROOT/"sub-store.bundle.js"
    upstream_bundle=SUBROOT/"sub-store.upstream.js"
    upstream_bytes=None
    sub_owned=False
    sub_cfg=None
    if SUBSTATE.is_file():
        sub_cfg=json.loads(SUBSTATE.read_text())
        sub_owned=bool(sub_cfg.get("owned"))
    if sub_owned:
        if upstream_bundle.is_symlink() or not upstream_bundle.is_file():
            raise Stop("sub-store.upstream.js 缺失或状态异常，未修改任何生产状态。")
        up_st=upstream_bundle.stat()
        if (os.geteuid()==0 and up_st.st_uid!=0) or (up_st.st_mode&0o022):
            raise Stop("sub-store.upstream.js 属主或权限不安全，未修改任何生产状态。")
        upstream_bytes=upstream_bundle.read_bytes()
        if hashlib.sha256(upstream_bytes).hexdigest()!=SUB_ASSETS[0][1]:
            raise Stop("sub-store.upstream.js 完整性校验失败，未修改任何生产状态。")
    with tempfile.TemporaryDirectory(dir=BASE,prefix=".viazen-rb-") as rb_work:
        verified_target=Path(rb_work)/raw_target.name
        atomic(verified_target,target_bytes,0o600)
        syntax=subprocess.run(["bash","-n",str(verified_target)],capture_output=True,text=True)
        if syntax.returncode!=0:
            raise Stop("目标回退脚本 bash 语法校验失败，未修改当前入口。")
        try:
            py_code=_extract_viazen_py_source(verified_target)
        except SyntaxError as exc:
            raise Stop(f"目标回退脚本 Python 载荷语法校验失败：{exc}") from exc
        router_files_before=None
        if sub_owned and active("viazen-substore.service"):
            try:
                raw_files=SubStore(sub_cfg).call("/api/files")
            except (Stop,OSError,ValueError,TypeError,http.client.HTTPException) as exc:
                raise Stop(f"回退前无法读取 Sub-Store 文件快照，已停止：{exc}") from exc
            if not isinstance(raw_files,list):
                raise Stop("回退前 Sub-Store 文件快照格式异常，已停止。")
            existing_before={row.get("name"):row for row in raw_files if isinstance(row,dict) and row.get("name")}
            for rf_name in (SINGBOX_ROUTER_FILE,MIHOMO_ROUTER_FILE):
                _assert_router_file_managed_or_absent(existing_before,rf_name)
            router_files_before={rf_name:existing_before.get(rf_name) for rf_name in (SINGBOX_ROUTER_FILE,MIHOMO_ROUTER_FILE)}
        shutil.rmtree(rb_snap_dir,ignore_errors=True)
        rb_snap_dir.mkdir(mode=0o700,parents=True,exist_ok=True)
        file_targets=[
            ("script",SCRIPT),
            ("bundle",live_bundle),
            ("upstream",upstream_bundle),
            ("substate",SUBSTATE),
            ("state",STATE),
            ("admin_conf",BASE/"substore-admin"/"nginx.conf"),
            ("agg_conf",BASE/"aggregate"/"nginx.conf"),
            ("bridge_conf",BASE/"substore-bridge"/"nginx.conf"),
            ("guard_nft",GUARD),
            ("substore_nft",BASE/"substore.nft"),
            ("mihomo_variant",share_mihomo_variant_path()),
        ]
        snap_files=[_snapshot_file_entry(rb_snap_dir,k,p) for k,p in file_targets]
        pdir=aggregate_profiles_dir()
        prof_entries=[]
        if pdir.is_dir():
            for idx,item in enumerate(sorted(pdir.iterdir())):
                if item.is_file() or item.is_symlink():
                    prof_entries.append(_snapshot_file_entry(rb_snap_dir,f"profile_{idx}",item))
        svc_names=("viazen-substore.service","viazen-substore-admin.service","viazen-aggregate.service","viazen-guard.service","viazen-substore-guard.service",FED_SERVICE)
        svc_states={svc:bool(active(svc)) for svc in svc_names}
        snap_meta={
            "schema":1,
            "target_name":raw_target.name,
            "target_label":target_label,
            "target_sha256":target_sha,
            "had_upgrade_journal":False,
            "files":snap_files,
            "profiles":{"exists":pdir.is_dir(),"entries":prof_entries},
            "services":svc_states,
            "router_files":router_files_before,
        }
        _fsync_dir(rb_snap_dir)
        atomic(rb_journal,json.dumps(snap_meta,ensure_ascii=False))
        _fsync_dir(BASE)
        runner_code=(
            "import json, sys\n"
            "from pathlib import Path\n"
            "target_p=Path(sys.argv[1])\n"
            "raw=target_p.read_text(encoding='utf-8')\n"
            "py=raw.split(\"<<'PY'\\n\",1)[1].rsplit(\"\\nPY\",1)[0]\n"
            "ns={'__name__':'viazen_rollback_target','__file__':str(target_p)}\n"
            "sys.argv=[str(target_p),str(target_p)]\n"
            "exec(compile(py,str(target_p),'exec'),ns)\n"
            "ns['recover_entry_rollback']=lambda *a,**k: None\n"
            "ns['upgrade_entry']()\n"
            "if ns['SUBSTATE'].is_file() and ns['active']('viazen-aggregate.service'):\n"
            "    sub_agg=json.loads(ns['SUBSTATE'].read_text())\n"
            "    pub_agg=sub_agg.get('publication') or {}\n"
            "    enabled=[c for c,rec in (pub_agg.get('collections') or {}).items() if isinstance(rec,dict) and rec.get('enabled')]\n"
            "    if sub_agg.get('owned') and enabled:\n"
            "        api=ns['SubStore'](sub_agg)\n"
            "        try:\n"
            "            api.wait_until_ready()\n"
            "        except Exception:\n"
            "            pass\n"
            "        if 'MIHOMO_ROUTER_FILE' not in ns:\n"
            "            for r in (api.call('/api/files') or []):\n"
            "                if (isinstance(r,dict) and r.get('name')=='viazen-mihomo-router'\n"
            "                        and r.get('source')=='local' and r.get('type')=='generic'\n"
            "                        and str(r.get('displayName') or '').startswith('ViaZen ')\n"
            "                        and '系统托管' in str(r.get('displayName') or '')):\n"
            "                    api.call('/api/file/viazen-mihomo-router',method='DELETE')\n"
            "                    break\n"
            "        ns['substore_publish'](sub_agg,api,batch={'publish':enabled})\n"
        )
        try:
            # Older trusted targets do not recognise the RC.16.3 public Host directive.
            # Reverse only an exact generated admin config under the existing rollback snapshot.
            if STATE.is_file() and target_label!="v2.0.2-rc.16.3-v11-rc4.2":
                admin_conf=BASE/"substore-admin"/"nginx.conf"
                old_admin=rollback_share_public_host_config(json.loads(STATE.read_text()),admin_conf)
                if old_admin is not None:
                    candidate=Path(rb_work)/"legacy-store-admin.conf"
                    atomic(candidate,old_admin)
                    operation(["nginx","-t","-c",candidate],name="核验旧版 Sub-Store 管理配置")
                    atomic(admin_conf,old_admin)
                    operation(["systemctl","reload",STORE_ADMIN_SERVICE],name="恢复旧版分享 Host 配置")
            if upstream_bytes is not None and live_bundle.is_file():
                atomic(live_bundle,upstream_bytes,0o644)
            proc=subprocess.run([sys.executable,"-c",runner_code,str(verified_target)],check=False)
            if proc.returncode!=0:
                raise Stop(f"目标脚本回退执行失败（退出码 {proc.returncode}）。")
            _verify_post_rollback_health(snap_meta)
        except Exception as primary_exc:
            try:
                recover_entry_rollback(rb_journal,rb_snap_dir)
            except Stop as rb_exc:
                raise Stop(f"{primary_exc}；{rb_exc}") from primary_exc
            if isinstance(primary_exc,Stop):
                raise
            raise Stop(f"回退过程发生异常：{primary_exc}，已恢复至回退前状态。") from primary_exc
        _cleanup_rollback_transaction(rb_journal,rb_snap_dir)
    print(f"已安全回退维护入口至 {target_label}（{raw_target.name}，SHA-256: {file_sha(SCRIPT)}），并通过服务及订阅核验。")


def main():
    option=sys.argv[2:]
    if not option:
        main_menu()
    elif option==["status"]:
        status()
    elif option==["backup"]:
        with shell_lock("S-UI 数据库备份"): official_backup()
    elif option==["upgrade-entry"]:
        with shell_lock("维护入口升级"): upgrade_entry()
    elif option and option[0]=="rollback-entry" and len(option)==2:
        with shell_lock("维护入口回退"): rollback_entry(Path(option[1]))
    elif option and option[0]=="upgrade" and len(option)<=2:
        upgrade(Path(option[1]).resolve() if len(option)==2 else None)
    elif option==["rollback-sui"]:
        with shell_lock("S-UI 回退"):
            restore_terminal()
            if confirm("按升级前检查点回退；升级后的 S-UI 数据变更会被替换"):
                restore_sui_generation(current(),sui_recovery_folder())
    elif option==["renew-hook"]:
        renew_hook()
    elif option==["acme-renew"]:
        acme_renew()
    elif option==["confirm-firewall"]:
        record_firewall_confirmation()
    elif option==["federation-daemon"]:
        run_federation_daemon()
    elif option==["federation-sync"]:
        require_root()
        cur=fed_sync_now(force_reconcile=True)
        print("联合聚合同步完成：",", ".join(fed_member_slugs(cur).values()))
    elif option==["browser-ddns-sync"]:
        with shell_lock("独立浏览器 DDNS"):
            result=bp_dns_sync()
            print("独立浏览器 DDNS：",result)
    elif option==["ddns-sync"]:
        require_root()
        res=ddns_sync_once(current())
        if not res.get("skipped"):
            print("DDNS 同步完成：",res["ip"],res["actions"])
    elif option in (["--help"],["-h"]):
        print("ViaZen V"+RELEASE+" Ultimate\nbash viazen.sh 打开中文菜单\nbash viazen.sh status 查看状态\nsudo bash viazen.sh backup 创建官方数据库备份")
    else:
        raise Stop("未知参数，可用 --help 查看。")


if __name__=="__main__":
    signal.signal(signal.SIGHUP,session_ended)
    signal.signal(signal.SIGTERM,session_ended)
    try:
        main()
    except (KeyboardInterrupt,EOFError):
        print("\n会话已结束。下次从状态或原部署计划检查未完成事项。",file=sys.stderr)
        sys.exit(130)
    except (Stop,OSError,ValueError) as exc:
        print(str(exc) if isinstance(exc,Stop) else "操作失败，请检查系统和服务状态。",file=sys.stderr)
        sys.exit(1)
PY
