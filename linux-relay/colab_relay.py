#!/usr/bin/env python3
"""Google-g4 Linux Relay Controller (VPS / NAS -> Colab G4 -> Local PC Bridge).

Zero third-party Python dependencies (Python 3.8+ standard library only).
Reuses `colab-tools/remote_deploy_cyberfrost_infernix.py` directly so server
deployments stay 100% identical to the tuned desktop setup (6M KV pool,
132 GiB RAM prefix cache, 4 concurrency, DFlash2 + N-gram tree speculation,
--a8-activations, --reasoning-loop conclude).
"""

import argparse
import base64
import collections
import hashlib
import hmac
import http.server
import ipaddress
import json
import os
import re
import shlex
import shutil
import signal
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Tuple


REPO_ROOT = Path(__file__).resolve().parent.parent
COLAB_TOOLS_DIR = REPO_ROOT / "colab-tools"
DEPLOY_PY = COLAB_TOOLS_DIR / "remote_deploy_cyberfrost_infernix.py"
DEPLOY_SGLANG_PY = COLAB_TOOLS_DIR / "remote_deploy_cyberfrost_sglang.py"
DEPLOY_LLAMA_PY = COLAB_TOOLS_DIR / "remote_deploy_llama.py"
LOCAL_CACHE_TAR = COLAB_TOOLS_DIR / "cache" / "infernix-serve-sm120a.tar.gz"
LOCAL_CACHE_SHA = COLAB_TOOLS_DIR / "cache" / "infernix-serve-sm120a.tar.gz.sha256"
REMOTE_DEPLOY_PY = "/content/remote_deploy_cyberfrost_infernix.py"
REMOTE_CACHE_PATH = "/content/infernix-work/infernix-serve-sm120a.tar.gz"
STATE_DIR = Path.home() / ".local" / "state" / "google-g4-relay"
TUNNEL_PID_FILE = STATE_DIR / "tunnel.pid"
TUNNEL_LOG_FILE = STATE_DIR / "tunnel.log"

PROXY_ENV_KEYS = (
    "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "WS_PROXY", "WSS_PROXY",
    "NO_PROXY", "http_proxy", "https_proxy", "all_proxy", "ws_proxy",
    "wss_proxy", "no_proxy",
)

TRANSIENT_ERR_RE = re.compile(
    r"WebSocketConnectionClosedException|Connection is already closed|SSLEOFError|"
    r"SSLError|EOF occurred|ConnectionResetError|RemoteDisconnected|ReadTimeout|"
    r"ConnectTimeout|ConnectionError|Max retries exceeded|HTTP 50[234]|"
    r"Too Many Requests|429|Temporary failure|timed out",
    re.IGNORECASE,
)


def log_line(msg: str, sink: Optional[List[str]] = None) -> None:
    ts = time.strftime("%H:%M:%S")
    line = f"[{ts}] {msg}"
    print(line, flush=True)
    if sink is not None:
        sink.append(line)


def find_colab_bin(explicit: str = "") -> str:
    if explicit and os.path.isfile(explicit):
        return explicit
    env_bin = (os.environ.get("COLAB_BIN") or "").strip()
    if env_bin and os.path.isfile(env_bin):
        return env_bin
    for cand in (
        str(Path.home() / ".local" / "bin" / "colab"),
        shutil.which("colab") or "",
    ):
        if cand and os.path.isfile(cand):
            return cand
    raise FileNotFoundError(
        "未找到 colab CLI。请先执行: uv tool install google-colab-cli && colab login"
    )


def find_ssh_key(explicit: str = "") -> str:
    if explicit and os.path.isfile(explicit):
        return explicit
    for name in ("id_ed25519", "id_rsa"):
        cand = Path.home() / ".ssh" / name
        if cand.is_file():
            return str(cand)
    raise FileNotFoundError(
        "未找到 SSH 私钥 (~/.ssh/id_ed25519)。请先执行: ssh-keygen -t ed25519 -N '' -f ~/.ssh/id_ed25519"
    )


def build_clean_env(proxy: str = "") -> Dict[str, str]:
    env = dict(os.environ)
    for k in list(env.keys()):
        if k in PROXY_ENV_KEYS or k.startswith("BUNDLE_"):
            env.pop(k, None)
    if proxy.strip():
        p = proxy.strip()
        env["HTTP_PROXY"] = p
        env["HTTPS_PROXY"] = p
        env["http_proxy"] = p
        env["https_proxy"] = p
        env["NO_PROXY"] = "127.0.0.1,localhost,::1"
        env["no_proxy"] = "127.0.0.1,localhost,::1"
    else:
        env["NO_PROXY"] = "*"
        env["no_proxy"] = "*"
    env["COLAB_CLI_REQUEST_TIMEOUT"] = "180"
    return env


def run_colab_cli(
    args: Sequence[str],
    colab_bin: str,
    proxy: str = "",
    max_attempts: int = 3,
    timeout_sec: int = 120,
) -> Tuple[int, str]:
    env = build_clean_env(proxy)
    last_rc = 1
    last_out = ""
    for attempt in range(1, max_attempts + 1):
        try:
            proc = subprocess.run(
                [colab_bin] + list(args),
                env=env,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                timeout=timeout_sec,
            )
            last_rc = proc.returncode
            last_out = proc.stdout or ""
        except subprocess.TimeoutExpired as exc:
            last_rc = 124
            last_out = f"timed out after {timeout_sec}s: {exc}"
        if last_rc == 0:
            return 0, last_out
        if attempt < max_attempts and TRANSIENT_ERR_RE.search(last_out):
            time.sleep(3 * attempt)
            continue
        break
    return last_rc, last_out


def exec_colab_py(
    session: str,
    code: str,
    colab_bin: str,
    proxy: str = "",
    timeout_sec: int = 45,
    max_attempts: int = 3,
) -> Tuple[int, str]:
    with tempfile.NamedTemporaryFile("w", suffix=".py", delete=False, encoding="utf-8", newline="\n") as fh:
        fh.write(code.replace("\r\n", "\n"))
        tmp_py = fh.name
    try:
        return run_colab_cli(
            ["exec", "-s", session, "-f", tmp_py, "--timeout", str(timeout_sec)],
            colab_bin=colab_bin,
            proxy=proxy,
            max_attempts=max_attempts,
            timeout_sec=timeout_sec + 30,
        )
    finally:
        try:
            os.remove(tmp_py)
        except OSError:
            pass


def upload_file_via_exec(
    session: str,
    local_path: Path,
    remote_path: str,
    colab_bin: str,
    proxy: str = "",
    chunk_chars: int = 24000,
) -> Tuple[int, str]:
    raw = local_path.read_bytes()
    sha = hashlib.sha256(raw).hexdigest().lower()
    b64 = base64.b64encode(raw).decode("ascii")
    total_chunks = max(1, (len(b64) + chunk_chars - 1) // chunk_chars)
    raw_chunk_bytes = (chunk_chars // 4) * 3
    remote_tmp = f"{remote_path}.tmp"

    for idx in range(total_chunks):
        part = b64[idx * chunk_chars : (idx + 1) * chunk_chars]
        offset = idx * raw_chunk_bytes
        is_first = idx == 0
        is_last = idx == total_chunks - 1
        py = (
            "import base64, hashlib, os\n"
            f"target = {remote_path!r}\n"
            f"tmp_path = {remote_tmp!r}\n"
            "parent = os.path.dirname(target)\n"
            "if parent: os.makedirs(parent, exist_ok=True)\n"
            f"data = base64.b64decode({part!r})\n"
            f"if {is_first}:\n"
            "    with open(tmp_path, 'wb') as f: f.write(data)\n"
            "else:\n"
            "    with open(tmp_path, 'r+b') as f:\n"
            f"        f.seek({offset}); f.write(data); f.truncate({offset} + len(data))\n"
            f"if {is_last}:\n"
            "    h = hashlib.sha256()\n"
            "    with open(tmp_path, 'rb') as f:\n"
            "        for blk in iter(lambda: f.read(65536), b''): h.update(blk)\n"
            "    got = h.hexdigest().lower()\n"
            f"    if got != {sha!r}:\n"
            "        try: os.remove(tmp_path)\n"
            "        except OSError: pass\n"
            f"        raise RuntimeError(f'SHA256 mismatch: expected {sha} got {{got}}')\n"
            "    os.replace(tmp_path, target)\n"
            "    print(f'UPLOAD_OK sha256={got} bytes={os.path.getsize(target)}')\n"
            "else:\n"
            f"    print('CHUNK_OK {idx + 1}/{total_chunks}')\n"
        )
        rc, out = exec_colab_py(session, py, colab_bin, proxy=proxy, timeout_sec=60, max_attempts=3)
        if rc != 0 or (is_last and "UPLOAD_OK" not in out):
            raise RuntimeError(f"分块上传 {remote_path} 失败 (chunk {idx + 1}/{total_chunks}): {out}")
    return len(raw), sha


def parse_sessions(output: str) -> List[Dict[str, Any]]:
    items: List[Dict[str, Any]] = []
    pat = re.compile(r"^\[([^\]]+)\]\s+(\S+)\s*\|\s*Hardware:\s*([^|]+)\|\s*Shape:\s*([^|]+)\|\s*Variant:\s*(\S+)")
    for raw in output.splitlines():
        m = pat.match(raw.strip())
        if not m:
            continue
        name = m.group(1).strip()
        ep = m.group(2).strip()
        hw = m.group(3).strip().upper()
        shape = m.group(4).strip()
        variant = m.group(5).strip().upper()
        is_gpu = variant == "GPU"
        is_cpu = (hw in ("CPU", "NONE")) and not is_gpu
        items.append({
            "name": name,
            "endpoint": ep,
            "hardware": hw,
            "shape": shape,
            "variant": variant,
            "is_orphan": name == "?",
            "is_gpu": is_gpu,
            "is_cpu": is_cpu,
            "raw": raw.strip(),
        })
    return items


def find_colab_cli_python(colab_bin: str) -> Optional[str]:
    candidates = [
        str(Path.home() / ".local" / "share" / "uv" / "tools" / "google-colab-cli" / "bin" / "python"),
        str(Path.home() / ".local" / "share" / "uv" / "tools" / "google-colab-cli" / "bin" / "python3"),
    ]
    try:
        first_line = Path(colab_bin).read_text(encoding="utf-8", errors="ignore").splitlines()[0]
        if first_line.startswith("#!"):
            shebang = first_line[2:].strip().split()[0]
            if os.path.isfile(shebang):
                candidates.insert(0, shebang)
    except Exception:
        pass
    for c in candidates:
        if os.path.isfile(c):
            return c
    return None


def adopt_orphan_gpu(session: str, endpoint: str, colab_bin: str, proxy: str = "") -> Tuple[bool, str]:
    cli_py = find_colab_cli_python(colab_bin)
    if not cli_py:
        return False, "未定位到 google-colab-cli 内部 Python 环境"
    code = (
        "import sys\n"
        "from colab_cli.common import State\n"
        "from colab_cli.state import SessionState\n"
        "name, ep = sys.argv[1], sys.argv[2]\n"
        "st = State()\n"
        "match = next((a for a in st.client.list_assignments() if a.endpoint == ep), None)\n"
        "if match is None: raise SystemExit(f'ENDPOINT_NOT_FOUND:{ep}')\n"
        "s = SessionState(\n"
        "    name=name, token=match.runtime_proxy_info.token, url=match.runtime_proxy_info.url,\n"
        "    endpoint=match.endpoint, token_expires_at=match.runtime_proxy_info.expires_at(),\n"
        "    variant=match.variant.name, accelerator=match.accelerator.value, machine_shape=match.machine_shape.name,\n"
        ")\n"
        "st.store.add(s)\n"
        "print(f'ADOPT_OK name={s.name} endpoint={s.endpoint} hw={s.accelerator}')\n"
    )
    proc = subprocess.run(
        [cli_py, "-c", code, session, endpoint],
        env=build_clean_env(proxy),
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        timeout=30,
    )
    return (proc.returncode == 0 and "ADOPT_OK" in proc.stdout), proc.stdout.strip()


def unassign_orphan(endpoint: str, colab_bin: str, proxy: str = "") -> Tuple[bool, str]:
    cli_py = find_colab_cli_python(colab_bin)
    if not cli_py:
        return False, "未定位到 google-colab-cli 内部 Python 环境"
    code = (
        "import sys\n"
        "from colab_cli.common import State\n"
        "ep = sys.argv[1]\n"
        "st = State()\n"
        "st.client.unassign(ep)\n"
        "for k, v in list(st.store.list().items()):\n"
        "    if v.endpoint == ep: st.store.remove(k)\n"
        "print(f'UNASSIGN_OK:{ep}')\n"
    )
    proc = subprocess.run(
        [cli_py, "-c", code, endpoint],
        env=build_clean_env(proxy),
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        timeout=30,
    )
    return (proc.returncode == 0 and "UNASSIGN_OK:" in proc.stdout), proc.stdout.strip()


def http_get_local(host: str, port: int, path: str, timeout: float = 3.0) -> Tuple[bool, int, str]:
    probe_host = "127.0.0.1" if host in ("0.0.0.0", "::", "") else host
    url = f"http://{probe_host}:{port}{path}"
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    req = urllib.request.Request(url, method="GET")
    try:
        with opener.open(req, timeout=timeout) as resp:
            return True, resp.status, resp.read().decode("utf-8", errors="replace")
    except urllib.error.HTTPError as exc:
        return False, exc.code, str(exc)
    except Exception as exc:
        return False, 0, str(exc)


def validate_bind_host(bind_host: str, allow_public: bool) -> str:
    h = (bind_host or "127.0.0.1").strip()
    if h in ("localhost", "127.0.0.1", "::1"):
        return h
    try:
        ip = ipaddress.ip_address(h)
        if ip.is_loopback:
            return h
        if not ip.is_unspecified:
            allowed_nets = (
                ipaddress.ip_network("10.0.0.0/8"),
                ipaddress.ip_network("172.16.0.0/12"),
                ipaddress.ip_network("192.168.0.0/16"),
                ipaddress.ip_network("100.64.0.0/10"),
                ipaddress.ip_network("fc00::/7"),
            )
            if any(ip.version == net.version and ip in net for net in allowed_nets):
                return h
    except ValueError:
        pass
    if not allow_public:
        raise ValueError(
            f"安全拦截：拒绝将推理端口绑定到非内网地址 {h!r}（可能被公网白嫖刷光 CU）。"
            "请绑定 127.0.0.1（推荐配合 SSH 转发）或 Tailscale/WireGuard 内网 IP；"
            "如确有防火墙保护，可显式追加 --i-understand-public-risk。"
        )
    return h


def write_ssh_config(session: str, colab_bin: str, ssh_key: str) -> Path:
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    cfg = STATE_DIR / f"colab_ssh_{re.sub(r'[^a-zA-Z0-9_-]', '_', session)}.cfg"
    text = (
        "Host colab-tunnel\n"
        "  HostName colab-runtime\n"
        "  User root\n"
        f"  IdentityFile \"{ssh_key}\"\n"
        "  IdentitiesOnly yes\n"
        "  StrictHostKeyChecking no\n"
        "  UserKnownHostsFile /dev/null\n"
        "  LogLevel ERROR\n"
        "  TCPKeepAlive yes\n"
        "  ServerAliveInterval 15\n"
        "  ServerAliveCountMax 3\n"
        "  ConnectTimeout 15\n"
        "  ExitOnForwardFailure yes\n"
        f"  ProxyCommand \"{colab_bin}\" ssh --proxy-mode --force -s \"{session}\"\n"
    )
    cfg.write_text(text, encoding="utf-8", newline="\n")
    os.chmod(cfg, 0o600)
    return cfg


def stop_local_tunnel(log_sink: Optional[List[str]] = None) -> int:
    stopped = 0
    if TUNNEL_PID_FILE.is_file():
        try:
            pid = int(TUNNEL_PID_FILE.read_text(encoding="utf-8").strip())
            if pid > 1 and pid != os.getpid():
                os.kill(pid, signal.SIGTERM)
                time.sleep(0.6)
                try:
                    os.kill(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                stopped += 1
        except Exception:
            pass
        try:
            TUNNEL_PID_FILE.unlink()
        except OSError:
            pass
    for pat in ("colab_ssh_", "ssh --proxy-mode"):
        proc = subprocess.run(["pkill", "-f", pat], check=False)
        if proc.returncode == 0:
            stopped += 1
    if log_sink is not None:
        log_line(f"已清理本地隧道相关进程组 (count={stopped})", log_sink)
    return stopped


def is_tunnel_pid_alive() -> Tuple[bool, Optional[int]]:
    if not TUNNEL_PID_FILE.is_file():
        return False, None
    try:
        pid = int(TUNNEL_PID_FILE.read_text(encoding="utf-8").strip())
        os.kill(pid, 0)
        return True, pid
    except Exception:
        return False, None


def run_tunnel_loop(args: argparse.Namespace) -> int:
    colab_bin = find_colab_bin(args.colab_bin)
    ssh_key = find_ssh_key(args.ssh_key)
    bind_host = validate_bind_host(args.bind, args.i_understand_public_risk)
    ssh_bin = shutil.which("ssh")
    if not ssh_bin:
        raise FileNotFoundError("未找到 OpenSSH 客户端 (ssh)，请安装 openssh-client")

    STATE_DIR.mkdir(parents=True, exist_ok=True)
    TUNNEL_PID_FILE.write_text(str(os.getpid()), encoding="utf-8")
    cfg = write_ssh_config(args.session, colab_bin, ssh_key)

    def _cleanup(*_a: Any) -> None:
        try:
            if TUNNEL_PID_FILE.is_file() and TUNNEL_PID_FILE.read_text().strip() == str(os.getpid()):
                TUNNEL_PID_FILE.unlink()
        except OSError:
            pass

    signal.signal(signal.SIGTERM, lambda s, f: (_cleanup(), sys.exit(0)))
    signal.signal(signal.SIGINT, lambda s, f: (_cleanup(), sys.exit(0)))

    fwd1 = f"{bind_host}:{args.local_port}:127.0.0.1:{args.remote_port}"
    fwd2 = f"{bind_host}:{args.secondary_local_port}:127.0.0.1:{args.secondary_remote_port}"
    backoff = [3, 5, 10, 15]
    b_idx = 0
    fails = 0

    try:
        while True:
            rc_s, out_s = run_colab_cli(["sessions"], colab_bin, proxy=args.proxy, max_attempts=3)
            if rc_s != 0:
                log_line(f"[WARN] colab sessions 查询失败，{backoff[b_idx]}s 后重试")
                time.sleep(backoff[b_idx])
                b_idx = min(b_idx + 1, len(backoff) - 1)
                continue
            sessions = parse_sessions(out_s)
            gpu_hit = [s for s in sessions if s["name"] == args.session and s["is_gpu"]]
            if not gpu_hit:
                log_line(f"[WARN] 云端未发现运行中的 GPU 实例 [{args.session}]，拒绝建连防误建纯 CPU 机，隧道退出。")
                return 2

            log_line(f"连接 SSH 隧道: {fwd1} & {fwd2} (session={args.session})")
            t0 = time.monotonic()
            proc = subprocess.Popen(
                [ssh_bin, "-F", str(cfg), "-N", "-L", fwd1, "-L", fwd2, "colab-tunnel"],
                env=build_clean_env(args.proxy),
            )
            ec = proc.wait()
            uptime = time.monotonic() - t0
            if args.once:
                return ec
            if uptime > 60:
                fails = 0
                b_idx = 0
            else:
                fails += 1
            wait_s = backoff[b_idx]
            b_idx = min(b_idx + 1, len(backoff) - 1)
            log_line(f"隧道断开 (exit={ec}, uptime={uptime:.1f}s, fails={fails})，{wait_s}s 后重连...")
            time.sleep(wait_s)
    finally:
        _cleanup()


def ensure_gpu_instance(
    session: str,
    gpu: str,
    colab_bin: str,
    proxy: str = "",
    skip_allocate: bool = False,
    clean_all_zombies: bool = False,
    alloc_attempts: int = 8,
    retry_interval: int = 20,
    sink: Optional[List[str]] = None,
) -> Dict[str, Any]:
    rc, out = run_colab_cli(["sessions"], colab_bin, proxy=proxy, max_attempts=3)
    if rc != 0:
        raise RuntimeError(f"colab sessions 失败 (exit={rc}): {out}")
    items = parse_sessions(out)
    existing = [s for s in items if s["name"] == session and s["is_gpu"]]
    if existing:
        log_line(f"复用已有 GPU 实例: {existing[0]['raw']}", sink)
        return existing[0]

    # 优先接管网页端抢到的未绑定 [?] GPU 实例
    want_hw = gpu.upper()
    orphans = [s for s in items if s["is_orphan"] and s["is_gpu"] and (want_hw == "AUTO" or s["hardware"] == want_hw)]
    if orphans:
        ok, msg = adopt_orphan_gpu(session, orphans[0]["endpoint"], colab_bin, proxy=proxy)
        if ok:
            log_line(f"已接管网页端孤儿 GPU 实例: {msg}", sink)
            return orphans[0]
        log_line(f"[WARN] 接管孤儿 GPU 失败: {msg}", sink)

    # 清理纯 CPU 或孤儿僵尸会话，防止 412 冲突
    for item in items:
        if item["is_cpu"] or item["is_orphan"]:
            log_line(f"清理僵尸会话: {item['raw']}", sink)
            if item["is_orphan"]:
                unassign_orphan(item["endpoint"], colab_bin, proxy=proxy)
            else:
                run_colab_cli(["stop", "-s", item["name"]], colab_bin, proxy=proxy, max_attempts=2)
        elif item["is_gpu"] and item["name"] != session:
            if clean_all_zombies:
                log_line(f"按 --clean-all-zombies 释放其他 GPU 实例: {item['raw']}", sink)
                run_colab_cli(["stop", "-s", item["name"]], colab_bin, proxy=proxy, max_attempts=2)
            else:
                raise RuntimeError(
                    f"检测到账号下存在其他活跃 GPU 实例: {item['raw']}。"
                    "为防 412 或双倍扣点已中止，请先 stop 或加 --clean-all-zombies。"
                )

    if skip_allocate:
        raise RuntimeError(f"未发现活跃 GPU 实例 [{session}]，且已指定 --skip-allocate。")

    plan: List[Tuple[str, int]] = (
        [("G4", 4), ("H100", 3), ("A100", 3)] if want_hw == "AUTO" else [(want_hw, alloc_attempts)]
    )
    for target_gpu, rounds in plan:
        for idx in range(1, rounds + 1):
            log_line(f"申请 {target_gpu} 显卡实例 [{session}] (第 {idx}/{rounds} 次)...", sink)
            rc_n, out_n = run_colab_cli(
                ["new", "-s", session, "--gpu", target_gpu],
                colab_bin=colab_bin,
                proxy=proxy,
                max_attempts=1,
                timeout_sec=150,
            )
            if rc_n == 0:
                rc2, out2 = run_colab_cli(["sessions"], colab_bin, proxy=proxy, max_attempts=2)
                hits = [s for s in parse_sessions(out2) if s["name"] == session and s["is_gpu"]]
                if hits:
                    log_line(f"抢卡成功: {hits[0]['raw']}", sink)
                    return hits[0]
            log_line(f"[WARN] {target_gpu} 第 {idx} 次未抢到: {out_n.strip()[:160]}", sink)
            if idx < rounds:
                time.sleep(retry_interval)
    raise RuntimeError(f"按策略 {gpu} 申请 GPU 均未成功，请稍后重试或在本地浏览器网页端连卡后自动接管。")


def resolve_cloud_deploy_plan(hardware: str) -> Dict[str, Any]:
    hw = (hardware or "").strip().upper()
    if hw == "G4":
        return {
            "hardware": hw,
            "engine": "infernix",
            "local_script": DEPLOY_PY,
            "remote_script": "/content/remote_deploy_cyberfrost_infernix.py",
            "ready_marker": "CYBERFROST_INFERNIX_DEPLOY_OK",
            "tmux_session": "deploy-cyberfrost-infernix",
            "work_dir": "/content/infernix-work",
            "log_file": "/content/infernix-work/deploy-cyberfrost.log",
            "upload_rclone": True,
            "push_infernix_cache": True,
        }
    if hw == "H100":
        return {
            "hardware": hw,
            "engine": "sglang",
            "local_script": DEPLOY_SGLANG_PY,
            "remote_script": "/content/remote_deploy_cyberfrost_sglang.py",
            "ready_marker": "DEPLOY_OK ",
            "tmux_session": "deploy-cyberfrost-sglang",
            "work_dir": "/content/sglang-work",
            "log_file": "/content/sglang-work/deploy-cyberfrost.log",
            "upload_rclone": True,
            "push_infernix_cache": False,
        }
    return {
        "hardware": hw or "UNKNOWN",
        "engine": "llama",
        "local_script": DEPLOY_LLAMA_PY,
        "remote_script": "/content/remote_deploy_llama.py",
        "ready_marker": "DEPLOY_OK ",
        "tmux_session": "deploy-cyberfrost-llama",
        "work_dir": "/content/llama-work",
        "log_file": "/content/llama-work/deploy-cyberfrost.log",
        "upload_rclone": False,
        "push_infernix_cache": False,
    }


def deploy_infernix_cloud(args: argparse.Namespace, sink: Optional[List[str]] = None) -> None:
    colab_bin = find_colab_bin(args.colab_bin)
    sess_obj = ensure_gpu_instance(
        session=args.session,
        gpu=args.gpu,
        colab_bin=colab_bin,
        proxy=args.proxy,
        skip_allocate=args.skip_allocate,
        clean_all_zombies=args.clean_all_zombies,
        sink=sink,
    )
    plan = resolve_cloud_deploy_plan(sess_obj.get("hardware", ""))
    local_script = Path(plan["local_script"])
    remote_script = str(plan["remote_script"])
    ready_marker = str(plan["ready_marker"])
    tmux_session = str(plan["tmux_session"])
    work_dir = str(plan["work_dir"])
    log_file = str(plan["log_file"])
    engine = str(plan["engine"])

    if not local_script.is_file():
        raise FileNotFoundError(f"缺少核心部署脚本: {local_script}")

    log_line(
        f"显卡分派: {sess_obj['hardware']} -> {local_script.name} (engine={engine})",
        sink,
    )
    log_line(f"上传 {local_script.name} 至云端 ({remote_script})...", sink)
    nbytes, sha = upload_file_via_exec(args.session, local_script, remote_script, colab_bin, proxy=args.proxy)
    log_line(f"脚本上传校验完成: {nbytes} bytes, sha256={sha[:12]}", sink)

    # 仅向支持并负责清理 /tmp/.rclone_deploy.conf 的部署脚本上传临时凭据
    remote_rclone = ""
    if plan["upload_rclone"] and not args.disable_gdrive:
        rc_local = Path(args.rclone_config) if args.rclone_config else (Path.home() / ".config" / "rclone" / "rclone.conf")
        if rc_local.is_file():
            upload_file_via_exec(args.session, rc_local, "/tmp/.rclone_deploy.conf", colab_bin, proxy=args.proxy)
            remote_rclone = "/tmp/.rclone_deploy.conf"
            log_line("已上传临时 rclone 凭据至 /tmp/.rclone_deploy.conf（部署后自动销毁）。", sink)

    # 仅 G4 (Blackwell sm_120a) 检查并推送本地 354MB 预编译包
    if plan["push_infernix_cache"] and LOCAL_CACHE_TAR.is_file():
        expected_sha = ""
        if LOCAL_CACHE_SHA.is_file():
            m = re.search(r"([0-9a-fA-F]{64})", LOCAL_CACHE_SHA.read_text(encoding="utf-8", errors="ignore"))
            if m:
                expected_sha = m.group(1).lower()
        if not expected_sha:
            h = hashlib.sha256()
            with LOCAL_CACHE_TAR.open("rb") as fh:
                for blk in iter(lambda: fh.read(1048576), b""):
                    h.update(blk)
            expected_sha = h.hexdigest().lower()

        chk_py = (
            f"import hashlib, os\np = {REMOTE_CACHE_PATH!r}\n"
            "if not os.path.isfile(p): print('CACHE_MISSING')\n"
            "else:\n"
            "    h = hashlib.sha256()\n"
            "    with open(p, 'rb') as f:\n"
            "        for b in iter(lambda: f.read(1048576), b''): h.update(b)\n"
            f"    print('CACHE_MATCH' if h.hexdigest().lower() == {expected_sha!r} else 'CACHE_MISMATCH')\n"
        )
        rc_c, out_c = exec_colab_py(args.session, chk_py, colab_bin, proxy=args.proxy, timeout_sec=60)
        if rc_c == 0 and "CACHE_MATCH" in out_c:
            log_line(f"云端预编译 infernix-serve 缓存一致 ({expected_sha[:12]})，直接复用。", sink)
        elif not remote_rclone:
            log_line("云端预编译缓存缺失且未配 Google Drive，通过 SSH 推送本地预编译包...", sink)
            ssh_key = find_ssh_key(args.ssh_key)
            cfg = write_ssh_config(args.session, colab_bin, ssh_key)
            ssh_bin = shutil.which("ssh") or "ssh"
            with LOCAL_CACHE_TAR.open("rb") as src_f:
                push = subprocess.run(
                    [
                        ssh_bin, "-F", str(cfg), "colab-tunnel",
                        f"mkdir -p /content/infernix-work && cat > {REMOTE_CACHE_PATH}.part && mv -f {REMOTE_CACHE_PATH}.part {REMOTE_CACHE_PATH}",
                    ],
                    stdin=src_f,
                    env=build_clean_env(args.proxy),
                )
            if push.returncode == 0:
                log_line("本地 354MB 预编译包推送完成。", sink)
            else:
                log_line(f"[WARN] SSH 推送预编译包失败 (exit={push.returncode})，云端将自动回退。", sink)

    if engine == "infernix":
        env_map = {
            "REMOTE_PORT": str(args.remote_port),
            "INFERNIX_MODEL_ID": args.model_id,
            "MAX_CONCURRENCY": str(args.max_concurrency),
            "VRAM_HEADROOM_MIB": str(args.vram_headroom_mib),
            "INFERNIX_HOST_CONTEXT_MIB": str(args.host_context_mib),
            "INFERNIX_RAM_FREE_MIB": str(args.ram_free_mib),
            "INFERNIX_NGRAM_RESIDENCY": args.ngram_residency,
            "INFERNIX_MAX_CONTEXT": str(args.max_context),
            "INFERNIX_KV_CAPACITY": str(args.kv_capacity),
            "INFERNIX_KV_DTYPE": args.kv_dtype,
            "INFERNIX_NGRAM_DRAFT_TOKENS": str(args.ngram_draft_tokens),
            "INFERNIX_NGRAM_MIN_MATCH": str(args.ngram_min_match),
            "INFERNIX_NGRAM_TREE_NODES": str(args.ngram_tree_nodes),
            "INFERNIX_PREFILL_SPLIT_WORKSPACE_MIB": str(args.prefill_split_workspace_mib),
            "INFERNIX_A8_ACTIVATIONS": "0" if args.disable_a8_activations else "1",
            "INFERNIX_REASONING_LOOP": args.reasoning_loop,
            "INFERNIX_CACHE_TAR": REMOTE_CACHE_PATH,
            "CYBERFROST_INFERNIX_HF_REPO": args.hf_repo or "",
            "HF_TOKEN": args.hf_token or os.environ.get("HF_TOKEN", ""),
            "GDRIVE_RCLONE_CONF": remote_rclone,
            "GDRIVE_REMOTE": args.gdrive_remote,
            "GDRIVE_ROOT": args.gdrive_root,
        }
    elif engine == "sglang":
        env_map = {
            "REMOTE_PORT": str(args.remote_port),
            "DEPLOY_MODE": "single",
            "GDRIVE_RCLONE_CONF": remote_rclone,
            "GDRIVE_REMOTE": args.gdrive_remote,
            "GDRIVE_ROOT": args.gdrive_root,
            "HF_TOKEN": args.hf_token or os.environ.get("HF_TOKEN", ""),
        }
    else:
        env_map = {
            "REMOTE_PORT": str(args.remote_port),
            "HF_TOKEN": args.hf_token or os.environ.get("HF_TOKEN", ""),
        }

    env_b64 = base64.b64encode(json.dumps(env_map).encode("utf-8")).decode("ascii")
    kick_py = (
        "import base64, json, os, shlex, subprocess\n"
        f"work_dir = {work_dir!r}\n"
        "os.makedirs(work_dir, exist_ok=True)\n"
        "subprocess.run('command -v tmux >/dev/null 2>&1 || (DEBIAN_FRONTEND=noninteractive apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq tmux)', shell=True, check=False)\n"
        f"cfg = json.loads(base64.b64decode({env_b64!r}).decode('utf-8'))\n"
        "ef = os.path.join(work_dir, '.deploy_env.sh')\n"
        "with open(ef, 'w', encoding='utf-8', newline='\\n') as fh:\n"
        "    for k, v in cfg.items():\n"
        "        fh.write(f'export {k}={shlex.quote(str(v))}\\n' if v else f'unset {k}\\n')\n"
        "os.chmod(ef, 0o600)\n"
        f"logf = {log_file!r}\n"
        "try: os.remove(logf)\n"
        "except FileNotFoundError: pass\n"
        f"tmux_name = {tmux_session!r}\n"
        "subprocess.run(f'tmux kill-session -t ={tmux_name} 2>/dev/null || true', shell=True, check=False)\n"
        f"cmd = f'source {{shlex.quote(ef)}} && rm -f {{shlex.quote(ef)}} && exec python3 -u {shlex.quote(remote_script)} > {{shlex.quote(logf)}} 2>&1'\n"
        "subprocess.run(['tmux', 'new-session', '-d', '-s', tmux_name, 'bash', '-lc', cmd], check=True)\n"
        "print('RELAY_DEPLOY_TMUX_STARTED')\n"
    )
    rc_k, out_k = exec_colab_py(args.session, kick_py, colab_bin, proxy=args.proxy, timeout_sec=60)
    if rc_k != 0 or "RELAY_DEPLOY_TMUX_STARTED" not in out_k:
        raise RuntimeError(f"启动云端部署 tmux 失败: {out_k}")
    log_line(f"云端部署 tmux ({tmux_session}) 已启动，开始轮询就绪状态...", sink)

    poll_py = (
        "import shlex, subprocess\n"
        f"tmux_name = {tmux_session!r}\n"
        f"logf = {log_file!r}\n"
        "alive = subprocess.run(f'tmux has-session -t ={tmux_name} 2>/dev/null', shell=True).returncode == 0\n"
        "print('DEPLOY_TMUX_ALIVE=' + ('1' if alive else '0'))\n"
        "print(subprocess.run(f'tail -n 20 {shlex.quote(logf)} 2>&1', shell=True, text=True, capture_output=True).stdout)\n"
    )
    for rnd in range(1, args.poll_max_rounds + 1):
        time.sleep(15)
        _, out_p = exec_colab_py(args.session, poll_py, colab_bin, proxy=args.proxy, timeout_sec=30)
        if ready_marker in out_p:
            log_line(f"云端推理引擎部署就绪 ({engine})！(轮询 #{rnd})", sink)
            return
        if "DEPLOY_TMUX_ALIVE=0" in out_p:
            raise RuntimeError(f"云端部署失败（tmux 提前退出）：\n{out_p}")
        tail = [ln.strip() for ln in out_p.splitlines() if ln.strip() and not ln.startswith("DEPLOY_TMUX_ALIVE=")]
        log_line(f"poll #{rnd}: {' | '.join(tail[-2:])}", sink)
    raise TimeoutError(f"等待云端 {ready_marker.strip()} 超时。")


def spawn_detached_tunnel(args: argparse.Namespace, sink: Optional[List[str]] = None) -> int:
    stop_local_tunnel(sink)
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    cmd = [
        sys.executable, str(Path(__file__).resolve()), "tunnel",
        "--session", args.session,
        "--bind", args.bind,
        "--local-port", str(args.local_port),
        "--remote-port", str(args.remote_port),
    ]
    if args.proxy:
        cmd.extend(["--proxy", args.proxy])
    if getattr(args, "i_understand_public_risk", False):
        cmd.append("--i-understand-public-risk")
    with TUNNEL_LOG_FILE.open("a", encoding="utf-8") as lf:
        proc = subprocess.Popen(cmd, stdout=lf, stderr=subprocess.STDOUT, start_new_session=True)
    log_line(f"已在后台拉起持久隧道守护进程 (PID={proc.pid}, bind={args.bind}:{args.local_port})", sink)
    for sec in range(1, 26):
        time.sleep(1)
        ok, code, body = http_get_local(args.bind, args.local_port, "/v1/models", timeout=2.0)
        if ok and code == 200 and ('"data"' in body or args.model_id in body):
            log_line(f"本机隧道就绪 ({sec}s): http://{args.bind}:{args.local_port}/v1/models -> 200 OK", sink)
            return proc.pid
    log_line("[WARN] 25s 内尚未探测到 200 OK，请检查 ~/.local/state/google-g4-relay/tunnel.log", sink)
    return proc.pid


def collect_status(
    session: str,
    bind: str,
    local_port: int,
    colab_bin: str = "",
    proxy: str = "",
    skip_cloud: bool = False,
) -> Dict[str, Any]:
    data: Dict[str, Any] = {
        "timestamp": time.strftime("%Y-%m-%d %H:%M:%S"),
        "session": session,
        "bind": bind,
        "local_port": local_port,
        "tunnel_alive": False,
        "tunnel_pid": None,
        "http_online": False,
        "model_id": "",
        "kv_used_pages": None,
        "kv_cap_pages": None,
        "requests_running": None,
        "active_assignments": None,
        "balance": "",
        "usage_rate": "",
        "cloud_sessions": [],
        "vram": "",
        "ram_avail_gib": None,
    }
    alive, pid = is_tunnel_pid_alive()
    data["tunnel_alive"] = alive
    data["tunnel_pid"] = pid

    ok_m, _, body_m = http_get_local(bind, local_port, "/v1/models", timeout=2.0)
    if ok_m:
        data["http_online"] = True
        m_id = re.search(r'"id"\s*:\s*"([^"]+)"', body_m)
        if m_id:
            data["model_id"] = m_id.group(1)
    ok_met, _, body_met = http_get_local(bind, local_port, "/metrics", timeout=2.0)
    if ok_met:
        for key, rx in (
            ("kv_used_pages", r"^infernix_device_kv_used_pages\s+(\d+)"),
            ("kv_cap_pages", r"^infernix_device_kv_capacity_pages\s+(\d+)"),
            ("requests_running", r"^infernix_requests_running\s+(\d+)"),
        ):
            m = re.search(rx, body_met, re.MULTILINE)
            if m:
                data[key] = int(m.group(1))

    if not skip_cloud:
        try:
            cb = find_colab_bin(colab_bin)
            rc_s, out_s = run_colab_cli(["sessions"], cb, proxy=proxy, max_attempts=2, timeout_sec=30)
            if rc_s == 0:
                data["cloud_sessions"] = parse_sessions(out_s)
            rc_u, out_u = run_colab_cli(["usage"], cb, proxy=proxy, max_attempts=2, timeout_sec=30)
            if rc_u == 0:
                mb = re.search(r"Current balance:\s*([^\r\n]+)", out_u)
                mr = re.search(r"Usage rate:\s*([^\r\n]+)", out_u)
                ma = re.search(r"Active assignments:\s*(\d+)", out_u)
                if mb: data["balance"] = mb.group(1).strip()
                if mr: data["usage_rate"] = mr.group(1).strip()
                if ma: data["active_assignments"] = int(ma.group(1))
            if any(s["name"] == session and s["is_gpu"] for s in data["cloud_sessions"]):
                hw_py = (
                    "import subprocess\n"
                    "g = subprocess.run(['nvidia-smi','--query-gpu=name,memory.used,memory.total,utilization.gpu','--format=csv,noheader'], text=True, capture_output=True).stdout.strip()\n"
                    "print('VRAM=' + g)\n"
                    "for ln in open('/proc/meminfo'):\n"
                    "    if ln.startswith('MemAvailable:'): print('RAM_GIB=' + f'{int(ln.split()[1])/1048576:.2f}'); break\n"
                )
                rc_h, out_h = exec_colab_py(session, hw_py, cb, proxy=proxy, timeout_sec=25, max_attempts=2)
                if rc_h == 0:
                    mv = re.search(r"^VRAM=(.+)$", out_h, re.MULTILINE)
                    mr2 = re.search(r"^RAM_GIB=([0-9.]+)$", out_h, re.MULTILINE)
                    if mv: data["vram"] = mv.group(1).strip()
                    if mr2: data["ram_avail_gib"] = float(mr2.group(1))
        except Exception as exc:
            data["cloud_error"] = str(exc)
    return data


def stop_all_cloud(session: str, colab_bin: str = "", proxy: str = "", sink: Optional[List[str]] = None) -> Dict[str, Any]:
    stop_local_tunnel(sink)
    cb = find_colab_bin(colab_bin)
    rc, out = run_colab_cli(["sessions"], cb, proxy=proxy, max_attempts=3)
    items = parse_sessions(out) if rc == 0 else []
    stopped: List[str] = []
    for item in items:
        if item["is_orphan"]:
            ok, _ = unassign_orphan(item["endpoint"], cb, proxy=proxy)
            if ok:
                stopped.append(item["endpoint"])
        else:
            r2, _ = run_colab_cli(["stop", "-s", item["name"]], cb, proxy=proxy, max_attempts=2)
            if r2 == 0:
                stopped.append(item["name"])
    if session not in stopped and not items:
        run_colab_cli(["stop", "-s", session], cb, proxy=proxy, max_attempts=1)
    _, usage_out = run_colab_cli(["usage"], cb, proxy=proxy, max_attempts=2)
    ma = re.search(r"Active assignments:\s*(\d+)", usage_out)
    active_after = int(ma.group(1)) if ma else -1
    log_line(f"收工停卡完成: stopped={stopped}, Active assignments={active_after}", sink)
    return {"stopped": stopped, "active_assignments": active_after}


WEB_HTML = """<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Google-g4 服务器中转控制台</title>
<style>
body{font-family:system-ui,-apple-system,Segoe UI,sans-serif;background:#f5f6f8;color:#1d1d22;margin:0;padding:20px}
.wrap{max-width:900px;margin:0 auto}
.card{background:#fff;border:1px solid #e5e7eb;border-radius:14px;padding:18px;margin-bottom:16px;box-shadow:0 2px 8px rgba(0,0,0,.04)}
h1{margin:0 0 8px;font-size:20px}.muted{color:#6b7280;font-size:13px}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(200px,1fr));gap:12px;margin:12px 0}
.stat{background:#f8f9fb;border:1px solid #eceef2;border-radius:10px;padding:12px}
.stat b{display:block;font-size:17px;margin-top:4px}
.btns{display:flex;flex-wrap:wrap;gap:10px;margin-top:12px}
button,select,input{font:inherit;border-radius:9px;padding:8px 14px;border:1px solid #d1d5db}
button{cursor:pointer;font-weight:600;background:#fff}
.primary{background:#16a34a;color:#fff;border-color:#16a34a}.blue{background:#2563eb;color:#fff;border-color:#2563eb}
.danger{background:#dc2626;color:#fff;border-color:#dc2626}
pre{background:#111827;color:#e5e7eb;padding:14px;border-radius:10px;max-height:340px;overflow:auto;font-size:12.5px;line-height:1.5}
</style></head><body><div class="wrap">
<div class="card"><h1>Google-g4 服务器中转控制台</h1><div class="muted">一键抢占 Colab GPU · 服务器常驻自愈隧道 · 安全桥接本机 OpenCode</div>
<div class="grid" id="stats">加载状态中...</div>
<div class="btns">
<select id="gpu"><option value="G4">G4 (96G 推荐)</option><option value="auto">智能阶梯 (G4→H100→A100)</option><option value="H100">H100 (80G)</option><option value="A100">A100</option></select>
<button class="primary" onclick="act('/api/start',{gpu:gpu.value})">一键抢机 + 部署 + 开隧道</button>
<button class="blue" onclick="act('/api/tunnel',{})">接管隧道(保活)</button>
<button onclick="act('/api/stop-tunnel',{})">释放服务器隧道</button>
<button onclick="refresh(false)">刷新状态</button>
<button class="danger" onclick="if(confirm('确认停止隧道并销毁云端全部 Colab 实例？')) act('/api/stop',{})">收工停卡防扣点</button>
</div>
<div class="muted" style="margin-top:10px" id="tokRow">如启用了访问令牌：<input id="tok" type="password" placeholder="Bearer Token" style="width:220px" onchange="localStorage.setItem('g4tok',this.value)"></div>
</div>
<div class="card"><b>运行日志</b><span class="muted" id="busy" style="margin-left:10px"></span><pre id="log">等待操作...</pre></div>
</div><script>
const tokEl=document.getElementById('tok');tokEl.value=localStorage.getItem('g4tok')||'';
function hdr(){const h={'Content-Type':'application/json'};if(tokEl.value)h['Authorization']='Bearer '+tokEl.value;return h;}
async function refresh(skipCloud){
  const r=await fetch('/api/status?skip_cloud='+(skipCloud?1:0),{headers:hdr()});
  if(r.status===401){document.getElementById('stats').innerText='鉴权失败：请在下方填入正确 Token';return;}
  const d=await r.json();
  document.getElementById('busy').innerText=d.task_running?('● 执行中: '+d.task_name):'● 空闲';
  document.getElementById('log').innerText=(d.logs||[]).join('\n')||'暂无日志';
  const s=d.status||{};
  const kv=(s.kv_used_pages!=null&&s.kv_cap_pages)?`${s.kv_used_pages}/${s.kv_cap_pages} (${(s.kv_used_pages/s.kv_cap_pages*100).toFixed(1)}%)`:'--';
  document.getElementById('stats').innerHTML=[
    ['推理端口', s.http_online?`🟢 在线 (${s.model_id||'OK'})`:'🔴 离线'],
    ['云端实例', s.active_assignments!=null?`Active: ${s.active_assignments} · ${s.balance||'--'}`:'--'],
    ['GPU / 显存', s.vram||'--'],
    ['KV 热池 / 并发', `${kv} · run=${s.requests_running??'--'}`],
  ].map(([k,v])=>`<div class="stat"><span class="muted">${k}</span><b>${v}</b></div>`).join('');
}
async function act(url,body){
  const r=await fetch(url,{method:'POST',headers:hdr(),body:JSON.stringify(body)});
  const d=await r.json();if(!r.ok)alert(d.error||'请求失败');
  refresh(true);
}
refresh(false);setInterval(()=>refresh(true),4000);
</script></body></html>"""


def run_web_server(args: argparse.Namespace) -> int:
    bind_host = validate_bind_host(args.web_bind, args.i_understand_public_risk)
    token = (args.token or os.environ.get("COLAB_RELAY_TOKEN") or "").strip()
    if bind_host not in ("127.0.0.1", "localhost", "::1") and not token:
        raise ValueError(
            f"安全拦截：Web 控制台绑定非环回地址 {bind_host} 时必须通过 --token 或 COLAB_RELAY_TOKEN 设置访问令牌！"
        )

    lock = threading.Lock()
    state: Dict[str, Any] = {
        "running": False,
        "task_name": "",
        "logs": collections.deque(maxlen=250),
    }

    def start_bg(name: str, fn: Any) -> Tuple[bool, str]:
        with lock:
            if state["running"]:
                return False, f"已有任务运行中: {state['task_name']}"
            state["running"] = True
            state["task_name"] = name
            state["logs"].clear()

        def worker() -> None:
            buf: List[str] = []
            try:
                log_line(f"=== 开始任务: {name} ===", buf)
                state["logs"].extend(buf)
                buf.clear()

                class LiveSink(list):
                    def append(self, item: str) -> None:
                        super().append(item)
                        state["logs"].append(item)

                fn(LiveSink())
                state["logs"].append(f"[{time.strftime('%H:%M:%S')}] ✓ 任务完成: {name}")
            except Exception as exc:
                state["logs"].append(f"[{time.strftime('%H:%M:%S')}] ✕ 任务失败: {exc}")
            finally:
                with lock:
                    state["running"] = False
                    state["task_name"] = ""

        threading.Thread(target=worker, daemon=True).start()
        return True, "started"

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, fmt: str, *a: Any) -> None:
            pass

        def _auth_ok(self) -> bool:
            if not token:
                return True
            hdr = self.headers.get("Authorization", "")
            got = hdr[7:].strip() if hdr.startswith("Bearer ") else ""
            return bool(got) and hmac.compare_digest(got, token)

        def _send_json(self, code: int, obj: Any) -> None:
            raw = json.dumps(obj, ensure_ascii=False).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def do_GET(self) -> None:
            if self.path == "/" or self.path.startswith("/?"):
                raw = WEB_HTML.encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)
                return
            if not self._auth_ok():
                self._send_json(401, {"error": "unauthorized"})
                return
            if self.path.startswith("/api/status"):
                skip = "skip_cloud=1" in self.path
                st = collect_status(
                    args.session, args.bind, args.local_port, args.colab_bin, args.proxy, skip_cloud=skip
                )
                self._send_json(200, {
                    "task_running": state["running"],
                    "task_name": state["task_name"],
                    "logs": list(state["logs"]),
                    "status": st,
                })
                return
            self._send_json(404, {"error": "not found"})

        def do_POST(self) -> None:
            if not self._auth_ok():
                self._send_json(401, {"error": "unauthorized"})
                return
            n = int(self.headers.get("Content-Length", "0") or "0")
            body = json.loads(self.rfile.read(n).decode("utf-8") or "{}") if n > 0 else {}
            if self.path == "/api/start":
                req_gpu = str(body.get("gpu") or args.gpu)
                def _do_start(sink: List[str]) -> None:
                    a = argparse.Namespace(**vars(args))
                    a.gpu = req_gpu
                    deploy_infernix_cloud(a, sink)
                    spawn_detached_tunnel(a, sink)
                ok, msg = start_bg(f"一键抢机部署 ({req_gpu})", _do_start)
                self._send_json(200 if ok else 409, {"ok": ok, "message": msg, "error": None if ok else msg})
                return
            if self.path == "/api/tunnel":
                ok, msg = start_bg("接管 / 重连 Colab 隧道", lambda sink: spawn_detached_tunnel(args, sink))
                self._send_json(200 if ok else 409, {"ok": ok, "message": msg, "error": None if ok else msg})
                return
            if self.path == "/api/stop-tunnel":
                with lock:
                    if state["running"]:
                        msg = f"已有任务运行中: {state['task_name']}"
                        self._send_json(409, {"ok": False, "message": msg, "error": msg})
                        return
                sink: List[str] = []
                stopped = stop_local_tunnel(sink)
                for ln in sink:
                    state["logs"].append(ln)
                self._send_json(200, {
                    "ok": True,
                    "stopped": stopped,
                    "message": f"已释放服务器隧道（保留云端实例，清理进程组={stopped}）",
                    "error": None,
                })
                return
            if self.path == "/api/stop":
                ok, msg = start_bg("收工停卡防扣点", lambda sink: stop_all_cloud(args.session, args.colab_bin, args.proxy, sink))
                self._send_json(200 if ok else 409, {"ok": ok, "message": msg, "error": None if ok else msg})
                return
            self._send_json(404, {"error": "not found"})

    class ReuseServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
        allow_reuse_address = True
        daemon_threads = True

    srv = ReuseServer((bind_host, args.web_port), Handler)
    log_line(f"Web 中转控制台已启动: http://{bind_host}:{args.web_port} (token={'已启用' if token else '未启用-仅限本机'})")
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        srv.server_close()
    return 0


def cmd_bridge_help(args: argparse.Namespace) -> int:
    host_hint = args.server_hint or f"{os.environ.get('USER', 'user')}@{socket.gethostname()}"
    print("=== 电脑端桥接方案（任选其一，严禁公网裸露 8080）===\n")
    print("1) Windows 电脑一键自愈桥接脚本（推荐，同时映射 8080 推理 + 8787 控制台）：")
    print(f"   powershell -ExecutionPolicy Bypass -File .\\linux-relay\\client-bridge.ps1 -Server \"{host_hint}\" -LocalPort {args.local_port} -WebPort {args.web_port}\n")
    print("2) 任意系统单行 OpenSSH 端口转发：")
    print(f"   ssh -N -o ServerAliveInterval=15 -L 127.0.0.1:{args.local_port}:127.0.0.1:{args.local_port} -L 127.0.0.1:{args.web_port}:127.0.0.1:{args.web_port} {host_hint}\n")
    print("3) Tailscale / WireGuard 私人内网直连（零隧道）：")
    print(f"   服务器端启动隧道时绑定内网 IP: python3 linux-relay/colab_relay.py tunnel --bind <VPS_TAILSCALE_IP> --local-port {args.local_port}")
    print(f"   电脑端 opencode.json 的 baseURL 改为: http://<VPS_TAILSCALE_IP>:{args.local_port}/v1")
    return 0


def add_common_args(p: argparse.ArgumentParser) -> None:
    p.add_argument("--session", default="colab-llm", help="Colab 实例会话名（默认 colab-llm）")
    p.add_argument("--colab-bin", default="", help="显式指定 colab 可执行文件路径")
    p.add_argument("--ssh-key", default="", help="显式指定 SSH 私钥路径（默认 ~/.ssh/id_ed25519）")
    p.add_argument("--proxy", default="", help="可选代理地址（海外 VPS 留空即可）")
    p.add_argument("--bind", default="127.0.0.1", help="中转监听网卡（默认 127.0.0.1，可填 Tailscale/WireGuard 内网 IP）")
    p.add_argument("--local-port", type=int, default=8080, help="中转服务器暴露的推理端口（默认 8080）")
    p.add_argument("--remote-port", type=int, default=18081, help="云端 Infernix 监听端口（默认 18081）")
    p.add_argument("--i-understand-public-risk", action="store_true", help="显式允许非内网地址绑定（不推荐）")


def add_deploy_args(p: argparse.ArgumentParser) -> None:
    p.add_argument("--gpu", default="G4", choices=["G4", "H100", "A100", "auto"], help="目标显卡（默认 G4，auto 为阶梯兜底）")
    p.add_argument("--skip-allocate", action="store_true", help="仅复用现有实例，绝不新抢卡")
    p.add_argument("--clean-all-zombies", action="store_true", help="允许清理账号下其他命名 GPU 实例")
    p.add_argument("--model-id", default="Cyber-Frost-35B")
    p.add_argument("--max-concurrency", type=int, default=4)
    p.add_argument("--vram-headroom-mib", type=int, default=512)
    p.add_argument("--host-context-mib", default="auto")
    p.add_argument("--ram-free-mib", type=int, default=16384)
    p.add_argument("--ngram-residency", default="ram", choices=["auto", "ram", "volume"])
    p.add_argument("--max-context", default="auto")
    p.add_argument("--kv-capacity", default="6291456", help="显存热 KV 池 token 数（默认 6291456 = 6M）")
    p.add_argument("--kv-dtype", default="int8", choices=["int8", "bf16", "bf16p", "fp8"])
    p.add_argument("--ngram-draft-tokens", type=int, default=15)
    p.add_argument("--ngram-min-match", type=int, default=10)
    p.add_argument("--ngram-tree-nodes", type=int, default=16)
    p.add_argument("--prefill-split-workspace-mib", type=int, default=384)
    p.add_argument("--disable-a8-activations", action="store_true")
    p.add_argument("--reasoning-loop", default="conclude", choices=["off", "stop", "conclude"])
    p.add_argument("--hf-repo", default="", help="可选私有 HF 预转换加速仓")
    p.add_argument("--hf-token", default="", help="可选 HF Token（默认读 HF_TOKEN 环境变量）")
    p.add_argument("--rclone-config", default="", help="可选 rclone.conf 路径（默认 ~/.config/rclone/rclone.conf）")
    p.add_argument("--gdrive-remote", default="gdrive")
    p.add_argument("--gdrive-root", default="Colab-Models")
    p.add_argument("--disable-gdrive", action="store_true")
    p.add_argument("--poll-max-rounds", type=int, default=95)


def main() -> int:
    parser = argparse.ArgumentParser(description="Google-g4 Linux 中转一键抢机与安全桥接控制器")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_start = sub.add_parser("start", help="一键抢机 + 部署满血 Infernix + 拉起后台隧道")
    add_common_args(p_start)
    add_deploy_args(p_start)
    p_start.add_argument("--no-tunnel", action="store_true", help="仅部署云端，不启动本机隧道")

    p_tun = sub.add_parser("tunnel", help="前台运行自愈 SSH 隧道（适合 systemd 托管）")
    add_common_args(p_tun)
    p_tun.add_argument("--secondary-local-port", type=int, default=18080)
    p_tun.add_argument("--secondary-remote-port", type=int, default=18080)
    p_tun.add_argument("--once", action="store_true")

    p_st = sub.add_parser("status", help="查看云端显存/余额与本地隧道健康状态")
    add_common_args(p_st)
    p_st.add_argument("--skip-cloud", action="store_true")
    p_st.add_argument("--json", action="store_true")

    p_stop = sub.add_parser("stop", help="收工停卡：停止本地隧道并销毁云端全部 Colab 实例")
    add_common_args(p_stop)

    p_st_tun = sub.add_parser("stop-tunnel", help="仅停止服务器本地隧道（保留云端 GPU 实例）")
    add_common_args(p_st_tun)

    p_web = sub.add_parser("web", help="启动轻量浏览器控制面板（默认仅绑 127.0.0.1:8787）")
    add_common_args(p_web)
    add_deploy_args(p_web)
    p_web.add_argument("--web-bind", default="127.0.0.1", help="Web 控制台监听地址（非环回须配 --token）")
    p_web.add_argument("--web-port", type=int, default=8787)
    p_web.add_argument("--token", default="", help="访问令牌（也可用环境变量 COLAB_RELAY_TOKEN）")

    p_br = sub.add_parser("bridge-cmd", help="输出供本地电脑一键桥接的 SSH / Tailscale 命令")
    p_br.add_argument("--server-hint", default="")
    p_br.add_argument("--local-port", type=int, default=8080)
    p_br.add_argument("--web-port", type=int, default=8787)

    args = parser.parse_args()
    if args.cmd == "start":
        deploy_infernix_cloud(args)
        if not args.no_tunnel:
            spawn_detached_tunnel(args)
        return 0
    if args.cmd == "tunnel":
        return run_tunnel_loop(args)
    if args.cmd == "status":
        st = collect_status(args.session, args.bind, args.local_port, args.colab_bin, args.proxy, skip_cloud=args.skip_cloud)
        if args.json:
            print(json.dumps(st, ensure_ascii=False, indent=2))
        else:
            print(f"=== Google-g4 中转状态 ({st['timestamp']}) ===")
            print(f"本地隧道: {'ALIVE (PID=' + str(st['tunnel_pid']) + ')' if st['tunnel_alive'] else 'DOWN'} | HTTP {st['bind']}:{st['local_port']}: {'ONLINE (' + st['model_id'] + ')' if st['http_online'] else 'OFFLINE'}")
            if st["kv_cap_pages"]:
                print(f"KV 热池:  {st['kv_used_pages']}/{st['kv_cap_pages']} 页 | running={st['requests_running']}")
            if not args.skip_cloud:
                print(f"云端实例: Active={st['active_assignments']} | 余额={st['balance'] or '--'} | 速率={st['usage_rate'] or '--'}")
                if st["vram"]:
                    print(f"云端硬件: {st['vram']} | 可用 RAM={st['ram_avail_gib']} GiB")
                for s in st["cloud_sessions"]:
                    print(f"  - {s['raw']}")
        return 0
    if args.cmd == "stop":
        stop_all_cloud(args.session, args.colab_bin, args.proxy)
        return 0
    if args.cmd == "stop-tunnel":
        stop_local_tunnel()
        return 0
    if args.cmd == "web":
        return run_web_server(args)
    if args.cmd == "bridge-cmd":
        return cmd_bridge_help(args)
    return 0


if __name__ == "__main__":
    sys.exit(main())
