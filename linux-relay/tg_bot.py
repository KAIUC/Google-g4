#!/usr/bin/env python3
"""Google-g4 Telegram Bot Controller (Zero third-party dependencies).

Uses Telegram Bot API Long Polling over HTTPS (outbound only, zero open ports).
Reuses `colab_relay.py` directly for one-tap GPU allocation, hardware-aware
deployment (G4 Infernix / H100 SGLang / A100 llama.cpp), tunnel healing,
multi-node relay switching (local + remote SSH relay nodes over loopback 8787),
HTML rich status cards, in-place progress editing, idle burn warnings, and
safe shutdown from mobile.
"""

import argparse
import collections
import datetime
import html
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Set, Tuple

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import colab_relay  # noqa: E402


TOKEN_REDACT_RE = re.compile(r"bot\d+:[A-Za-z0-9_-]{10,}")
SAFE_SSH_TARGET_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._@-]*$")
SAFE_NODE_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]{0,23}$")
REGION_MAP = {
    "use1": "美东 us-east1",
    "use4": "美东 us-east4",
    "use5": "美东俄亥俄 us-east5",
    "usc1": "美中 us-central1",
    "usw1": "美西 us-west1",
    "usw2": "美西 us-west2",
    "usw4": "美西 us-west4",
    "euw1": "欧洲 eu-west1",
    "euw4": "欧洲 eu-west4",
    "asia": "亚太",
}


class RelayNode:
    def __init__(self, node_id: str, label: str, ssh_target: str, web_port: int = 8787) -> None:
        self.node_id = node_id
        self.label = label
        self.ssh_target = ssh_target
        self.web_port = int(web_port)

    @property
    def is_local(self) -> bool:
        return self.ssh_target.lower() in ("local", "localhost", "127.0.0.1", "self")

    @property
    def display_title(self) -> str:
        return f"{self.label} ({self.node_id})" if self.label and self.label != self.node_id else self.node_id


def parse_relay_nodes(raw: str, default_web_port: int = 8787) -> List[RelayNode]:
    """Parse TG_RELAY_NODES string like: 'vps1=VPS1 洛杉矶|local,vps2=VPS2 洛杉矶|vps2'."""
    text = (raw or "").strip()
    if not text:
        return [RelayNode("local", "本机中转", "local", default_web_port)]

    nodes: List[RelayNode] = []
    seen: Set[str] = set()
    for part in re.split(r"[,;\n]+", text):
        item = part.strip()
        if not item:
            continue
        if "=" in item:
            node_id, rest = item.split("=", 1)
            node_id = node_id.strip()
            rest = rest.strip()
        else:
            node_id = item
            rest = item

        if not SAFE_NODE_ID_RE.match(node_id):
            raise ValueError(f"TG_RELAY_NODES 包含非法节点 ID: {node_id!r}")
        if node_id in seen:
            continue

        if "|" in rest:
            pieces = [p.strip() for p in rest.split("|")]
            label = pieces[0] or node_id
            ssh_target = pieces[1] if len(pieces) >= 2 and pieces[1] else ("local" if not nodes else node_id)
            port = int(pieces[2]) if len(pieces) >= 3 and pieces[2].isdigit() else default_web_port
        else:
            label = rest or node_id
            ssh_target = "local" if (not nodes and rest.lower() in ("local", "localhost", "self")) else node_id
            port = default_web_port

        if ssh_target.lower() not in ("local", "localhost", "127.0.0.1", "self"):
            if not SAFE_SSH_TARGET_RE.match(ssh_target) or ssh_target.startswith("-"):
                raise ValueError(f"TG_RELAY_NODES 节点 {node_id!r} 的 SSH 目标不合法: {ssh_target!r}")

        seen.add(node_id)
        nodes.append(RelayNode(node_id, label, ssh_target, port))

    if not nodes:
        return [RelayNode("local", "本机中转", "local", default_web_port)]
    return nodes


def redact_token(text: str) -> str:
    return TOKEN_REDACT_RE.sub("bot<REDACTED>", text or "")


def esc(text: Any) -> str:
    return html.escape("" if text is None else str(text), quote=False)


def parse_allowed_chat_ids(raw: str) -> Set[int]:
    ids: Set[int] = set()
    for part in re.split(r"[\s,;]+", (raw or "").strip()):
        if not part:
            continue
        try:
            ids.add(int(part))
        except ValueError as exc:
            raise ValueError(f"TG_ALLOWED_CHAT_IDS 包含非法数字 ID: {part!r}") from exc
    if not ids:
        raise ValueError(
            "安全拦截：必须通过 --allowed-chat-ids 或环境变量 TG_ALLOWED_CHAT_IDS 配置至少一个允许的 Telegram Chat ID！"
        )
    return ids


def get_display_tz() -> Tuple[datetime.timezone, str]:
    raw = (os.environ.get("TG_TZ_OFFSET") or "8").strip()
    try:
        hours = float(raw)
    except ValueError:
        hours = 8.0
    hours = max(-12.0, min(14.0, hours))
    tz = datetime.timezone(datetime.timedelta(hours=hours))
    sign = "+" if hours >= 0 else ""
    label = f"UTC{sign}{int(hours)}" if hours == int(hours) else f"UTC{sign}{hours:g}"
    return tz, label


def format_now_local() -> str:
    tz, label = get_display_tz()
    now_dt = datetime.datetime.now(tz)
    return f"{now_dt.strftime('%m-%d %H:%M:%S')} {label}"


def format_duration(seconds: float) -> str:
    total = max(0, int(seconds))
    mins, secs = divmod(total, 60)
    hrs, mins = divmod(mins, 60)
    if hrs > 0:
        return f"{hrs}h {mins:02d}m {secs:02d}s"
    if mins > 0:
        return f"{mins:02d}:{secs:02d}"
    return f"{secs}s"


def render_bar(ratio: float, width: int = 10) -> str:
    clamped = max(0.0, min(1.0, float(ratio)))
    filled = int(round(clamped * width))
    return "▓" * filled + "░" * (width - filled)


def parse_float(text: str) -> Optional[float]:
    if not text:
        return None
    m = re.search(r"(\d+(?:\.\d+)?)", str(text).replace(",", ""))
    return float(m.group(1)) if m else None


def parse_gpu_utilization_pct(vram_text: str) -> Optional[float]:
    if not vram_text:
        return None
    best: Optional[float] = None
    for line in str(vram_text).splitlines():
        matches = re.findall(r"(\d+(?:\.\d+)?)\s*%", line)
        if matches:
            val = float(matches[-1])
            if best is None or val > best:
                best = val
    return best


def parse_vram_summary(vram_text: str) -> Optional[Dict[str, Any]]:
    if not vram_text:
        return None
    first = str(vram_text).splitlines()[0].strip()
    parts = [p.strip() for p in first.split(",")]
    if len(parts) < 3:
        return None
    name = (
        parts[0]
        .replace("NVIDIA ", "")
        .replace(" Server Edition", "")
        .strip()
    )
    used_mib = parse_float(parts[1])
    total_mib = parse_float(parts[2])
    util_pct = parse_float(parts[3]) if len(parts) >= 4 else parse_gpu_utilization_pct(first)
    if used_mib is None or total_mib is None or total_mib <= 0:
        return None
    return {
        "name": name,
        "used_gib": used_mib / 1024.0,
        "total_gib": total_mib / 1024.0,
        "pct": (used_mib / total_mib) * 100.0,
        "util_pct": util_pct,
    }


def resolve_region_label(endpoint: str) -> str:
    if not endpoint:
        return ""
    m = re.search(r"gpu-[a-z0-9]+-[a-z0-9]+-([a-z0-9]+)-[a-z0-9]+", endpoint, re.IGNORECASE)
    if not m:
        return ""
    zone = m.group(1).lower()
    for prefix, label in REGION_MAP.items():
        if zone.startswith(prefix):
            return label
    return zone


def build_main_keyboard(
    tunnel_active: bool = False,
    nodes: Optional[Sequence[RelayNode]] = None,
    active_node_id: str = "",
) -> Dict[str, Any]:
    rows: List[List[Dict[str, str]]] = []
    if nodes and len(nodes) > 1:
        node_row: List[Dict[str, str]] = []
        for nd in nodes:
            prefix = "✅ " if nd.node_id == active_node_id else "⚪ "
            node_row.append({"text": f"{prefix}{nd.label}", "callback_data": f"node:{nd.node_id}"})
            if len(node_row) == 2:
                rows.append(node_row)
                node_row = []
        if node_row:
            rows.append(node_row)

    tunnel_btn = (
        {"text": "🔓 释放隧道(让电脑)", "callback_data": "stop_tunnel"}
        if tunnel_active
        else {"text": "🔌 接管隧道(保活)", "callback_data": "tunnel"}
    )
    rows.extend([
        [
            {"text": "🚀 抢 G4 满血", "callback_data": "start:G4"},
            {"text": "⚡ 阶梯兜底", "callback_data": "start:auto"},
        ],
        [
            {"text": "📊 刷新状态", "callback_data": "status"},
            tunnel_btn,
        ],
        [
            {"text": "📜 运行日志", "callback_data": "logs"},
            {"text": "🛑 收工停卡", "callback_data": "stop_ask"},
        ],
        [
            {"text": "💻 电脑怎么连？", "callback_data": "connect"},
        ],
    ])
    return {"inline_keyboard": rows}


def build_stop_confirm_keyboard() -> Dict[str, Any]:
    return {
        "inline_keyboard": [
            [
                {"text": "✅ 确认停卡并销毁实例", "callback_data": "stop_confirm"},
            ],
            [
                {"text": "↩️ 取消并返回面板", "callback_data": "cancel"},
            ],
        ]
    }


def build_idle_warn_keyboard() -> Dict[str, Any]:
    return {
        "inline_keyboard": [
            [
                {"text": "🛑 立即收工停卡", "callback_data": "stop_ask"},
                {"text": "🔕 延后6h(继续保活)", "callback_data": "snooze_idle_6h"},
            ],
            [
                {"text": "🔕 1小时后再提醒", "callback_data": "snooze_idle"},
                {"text": "📊 刷新最新状态", "callback_data": "status"},
            ],
        ]
    }


def build_subpage_keyboard(refresh_action: str = "") -> Dict[str, Any]:
    rows: List[List[Dict[str, str]]] = []
    if refresh_action == "logs":
        rows.append([
            {"text": "🔄 刷新日志", "callback_data": "logs"},
            {"text": "📊 查看状态", "callback_data": "status"},
        ])
    elif refresh_action == "connect":
        rows.append([
            {"text": "🔌 接管服务器隧道", "callback_data": "tunnel"},
            {"text": "📊 查看状态", "callback_data": "status"},
        ])
    rows.append([{"text": "⬅️ 返回主面板", "callback_data": "menu"}])
    return {"inline_keyboard": rows}


def format_welcome_text(
    idle_warn_mins: int = 60,
    active_node: Optional[RelayNode] = None,
    node_count: int = 1,
) -> str:
    idle_tag = f"已开启（连续闲置 {idle_warn_mins} 分钟提醒）" if idle_warn_mins > 0 else "已关闭"
    lines = [
        "<b>🤖 Google-g4 算力遥控中枢</b>",
        "<i>海外中转抢卡 · 满血 6M KV 部署 · 零端口暴露</i>",
    ]
    if active_node is not None and node_count > 1:
        lines.append(f"📡 <b>当前执行节点</b>：<code>{esc(active_node.display_title)}</code>（点首排按钮一键切换）")
    lines.extend([
        "",
        "<b>快捷功能</b>",
        "• 🚀 <b>抢 G4 满血</b>：抢 G4 + 满血 6M KV 部署 + 自动服务器保活",
        "• ⚡ <b>阶梯兜底</b>：G4 → H100(SGLang) → A100(llama.cpp)",
        "• 📊 <b>刷新状态</b>：实时显存、续航、KV 热池与实例区位",
        "• 🔌 <b>接管隧道(保活)</b>：电脑不在线时转服务器 24h 占卡防回收",
        "• 🛑 <b>收工停卡</b>：二次确认销毁全部实例，彻底止费",
        "",
        "💡 <i>电脑在线时在桌面控制台点「静默启动 / 重连隧道」，会自动释放服务器隧道并优先切回电脑直连。</i>",
        f"🛡 防烧钱看门狗：{esc(idle_tag)}",
        "👇 点下方按钮即可操作，原地刷新不刷屏：",
    ])
    return "\n".join(lines)


def format_connect_guide_text(local_port: int = 8080, active_node: Optional[RelayNode] = None) -> str:
    server_alias = "vps1"
    if active_node is not None and active_node.node_id != "local":
        server_alias = active_node.node_id
    cmd = f"powershell -NoProfile -ExecutionPolicy Bypass -File .\\linux-relay\\client-bridge.ps1 -Server {server_alias}"
    return "\n".join([
        "<b>💻 手机抢到卡后，电脑如何连接？</b>",
        "",
        "<b>方式 1 · 电脑在线一键直连（推荐 · 自动双向防互踢）</b>",
        "1. 在电脑打开 <b>Colab 算力控制台</b>（<code>ColabControl.exe</code>）",
        "2. 点击 <b>「静默启动 / 重连隧道」</b>",
        "3. 控制台会<b>自动通知服务器释放隧道</b>，并优先切回电脑本机直连（自动接管 <code>[?]</code> 孤儿卡，若本机断连则自动兜底桥接服务器）",
        "4. 准备关电脑但想保住卡不被回收：点控制台「更多工具 ▾ → 交接隧道给服务器保活」，或直接在本机器人点 <b>「🔌 接管隧道(保活)」</b>",
        "",
        f"<b>方式 2 · 命令行桥接当前节点 <code>{esc(server_alias)}</code>（点代码可复制）</b>",
        f"<pre>{esc(cmd)}</pre>",
        "",
        f"<i>提示：桥接成功后本机 <code>127.0.0.1:{int(local_port)}/v1</code> 立即可用，浏览器还可打开 <code>http://127.0.0.1:8787</code>。</i>",
    ])


def format_stop_confirm_text(
    st: Optional[Dict[str, Any]] = None,
    active_node: Optional[RelayNode] = None,
) -> str:
    lines = [
        "<b>⚠️ 确认收工停卡？</b>",
        "",
        "此操作将停止所有中转服务器隧道并<b>销毁云端全部 Colab 实例</b>：",
        "• 当前显存中的 KV 上下文会被释放",
        "• 云端算力计费将立即归零（<code>Active = 0</code>）",
    ]
    if active_node is not None and active_node.node_id != "local":
        lines.append(f"• 执行节点：<code>{esc(active_node.display_title)}</code>")
    if st:
        active = st.get("active_assignments")
        rate = st.get("usage_rate") or ""
        bal = st.get("balance") or ""
        if active is not None:
            meta = f"Active={active}"
            if rate:
                meta += f" · {rate}"
            if bal:
                meta += f" · 余额 {bal}"
            lines.append(f"• 当前账单态：<code>{esc(meta)}</code>")
    lines.append("")
    lines.append("请确认是否立即执行：")
    return "\n".join(lines)


def format_idle_warning_text(st: Dict[str, Any], idle_mins: int) -> str:
    bal_raw = st.get("balance") or "--"
    rate_raw = st.get("usage_rate") or "--"
    bal_num = parse_float(bal_raw)
    rate_num = parse_float(rate_raw)

    burn_est = ""
    if rate_num and rate_num > 0:
        wasted = (idle_mins / 60.0) * rate_num
        burn_est = f"（本次闲置约消耗 <b>{wasted:.1f} CU</b>）"

    bal_line = f"{esc(bal_raw.replace(' compute units', ' CU'))}"
    if rate_raw and rate_raw != "--":
        bal_line += f" · <code>{esc(rate_raw)}</code>"
    if bal_num and rate_num and rate_num > 0:
        bal_line += f"（余约 <b>{bal_num / rate_num:.1f}h</b>）"

    lines = [
        f"<b>⏰ 云端 GPU 已连续闲置约 {int(idle_mins)} 分钟</b>",
        f"💸 防烧钱提醒{burn_est}",
        "",
        f"• <b>余额与速率</b>：{bal_line}",
    ]
    vinfo = parse_vram_summary(st.get("vram", ""))
    if vinfo:
        lines.append(
            f"• <b>显卡状态</b>：{esc(vinfo['name'])} · "
            f"<code>{vinfo['used_gib']:.1f}/{vinfo['total_gib']:.1f} GiB</code>"
        )
    elif st.get("vram"):
        lines.append(f"• <b>云端硬件</b>：<code>{esc(st['vram'])}</code>")
    lines.extend([
        "",
        "<i>仅温和提醒，绝不会自动停卡；暂不使用可一键停卡省点。</i>",
    ])
    return "\n".join(lines)


def format_status_text(
    st: Dict[str, Any],
    task_running: bool,
    task_name: str,
    node_label: str = "",
) -> str:
    active = st.get("active_assignments")
    http_online = bool(st.get("http_online"))
    tunnel_alive = bool(st.get("tunnel_alive"))

    if task_running:
        header_icon = "⏳"
        state_badge = f"执行中：{esc(task_name)}"
    elif http_online:
        header_icon = "🟢"
        state_badge = "在线就绪"
    elif active is not None and int(active) > 0:
        header_icon = "🟡"
        state_badge = "云端运行中（未走当前节点中转）"
    elif active == 0:
        header_icon = "⚪"
        state_badge = "已关机待机（0 扣点）"
    else:
        header_icon = "📊"
        state_badge = "状态已更新"

    lines = [
        f"<b>{header_icon} Google-g4 算力面板</b>  <code>{esc(format_now_local())}</code>",
    ]
    if node_label:
        lines.append(f"📡 <b>当前节点</b>：<code>{esc(node_label)}</code>")
    lines.append(f"<b>当前状态</b>：{state_badge}")
    lines.append("")

    # 1. 通道与模型区块
    if http_online:
        model_id = st.get("model_id") or "OK"
        pid_str = f"PID {st.get('tunnel_pid')}" if st.get("tunnel_pid") else "活跃"
        lines.append(f"🔗 <b>中转通道</b>：🟢 服务器 24h 保活中 · <code>{esc(model_id)}</code>（{esc(pid_str)}）")
    elif tunnel_alive:
        lines.append(f"🔗 <b>中转通道</b>：🟡 隧道建连中（PID {esc(st.get('tunnel_pid'))}）")
    elif active is not None and int(active) > 0:
        lines.append("🔗 <b>中转通道</b>：🟡 当前未由本节点保活（可能走电脑直连或其他节点）")
        lines.append("   <i>电脑不在线或关机前点「🔌 接管隧道(保活)」可转本节点 24h 防回收</i>")
    else:
        lines.append("🔗 <b>中转通道</b>：⚪ 未连接")

    # 2. KV 热池与并发
    kv_used = st.get("kv_used_pages")
    kv_cap = st.get("kv_cap_pages")
    req_run = st.get("requests_running")
    if kv_used is not None and kv_cap:
        ratio = kv_used / kv_cap
        cap_m = (kv_cap * 64) / 1048576.0
        run_tag = f"⚡ 生成中 ({req_run})" if (req_run and int(req_run) > 0) else "空闲 (0 并发)"
        lines.append(
            f"🧠 <b>KV 热池</b>：<code>{render_bar(ratio)}</code> "
            f"<b>{ratio * 100:.1f}%</b>（~{cap_m:.1f}M · {run_tag}）"
        )
    elif req_run is not None:
        run_tag = f"⚡ 生成中 ({req_run})" if int(req_run) > 0 else "空闲 (0 并发)"
        lines.append(f"🧠 <b>推理并发</b>：{run_tag}")

    # 3. 云端硬件与显存进度条
    vinfo = parse_vram_summary(st.get("vram", ""))
    if vinfo:
        util_str = f" · GPU {vinfo['util_pct']:.0f}%" if vinfo.get("util_pct") is not None else ""
        ram = st.get("ram_avail_gib")
        ram_str = f" · RAM余 {ram:.1f}G" if ram is not None else ""
        lines.append(f"🎮 <b>云端显卡</b>：{esc(vinfo['name'])}{util_str}")
        lines.append(
            f"💾 <b>显存占用</b>：<code>{render_bar(vinfo['pct'] / 100.0)}</code> "
            f"<b>{vinfo['used_gib']:.1f}/{vinfo['total_gib']:.1f} GiB</b> ({vinfo['pct']:.0f}%){ram_str}"
        )
    elif st.get("vram"):
        ram = st.get("ram_avail_gib")
        ram_str = f" | RAM余 {ram:.1f} GiB" if ram is not None else ""
        lines.append(f"🎮 <b>云端硬件</b>：<code>{esc(st['vram'])}{ram_str}</code>")

    # 4. 账单与续航区块
    bal_raw = st.get("balance") or ""
    rate_raw = st.get("usage_rate") or ""
    bal_short = bal_raw.replace(" compute units", " CU").strip() or "--"
    bal_num = parse_float(bal_raw)
    rate_num = parse_float(rate_raw)
    eta_str = ""
    if bal_num and rate_num and rate_num > 0:
        hrs = bal_num / rate_num
        eta_str = f" · 约 <b>{hrs:.0f}h</b>" if hrs >= 24 else f" · 约 <b>{hrs:.1f}h</b>"
    act_str = str(active) if active is not None else "--"
    rate_part = f" · <code>{esc(rate_raw)}</code>" if rate_raw else ""
    lines.append(f"💰 <b>算力账单</b>：Active <b>{esc(act_str)}</b> · <b>{esc(bal_short)}</b>{rate_part}{eta_str}")

    # 5. 实例会话区位
    sessions = st.get("cloud_sessions") or []
    for sess in sessions:
        name = sess.get("name") or "?"
        ep = sess.get("endpoint") or ""
        hw = sess.get("hardware") or ""
        region = resolve_region_label(ep)
        reg_part = f" · {region}" if region else ""
        if ep:
            lines.append(f"☁️ <b>实例会话</b>：<code>[{esc(name)}]</code> {esc(hw)}{esc(reg_part)}")
            lines.append(f"   <code>{esc(ep)}</code>")
        else:
            lines.append(f"☁️ <b>实例会话</b>：<code>{esc(sess.get('raw', ''))}</code>")

    if st.get("cloud_error"):
        lines.append(f"⚠️ <b>云端提示</b>：<code>{esc(st['cloud_error'])}</code>")

    return "\n".join(lines)


def _infer_deploy_stage(logs: Sequence[str], is_deploy: bool) -> int:
    joined = "\n".join(logs)
    if not is_deploy:
        if "本机隧道就绪" in joined or "收工停卡完成" in joined:
            return 3
        if "拉起持久隧道" in joined or "清理本地隧道" in joined:
            return 2
        return 1
    if "本机隧道就绪" in joined:
        return 4
    if "部署就绪" in joined or "拉起持久隧道" in joined:
        return 3
    if "上传" in joined or "云端部署 tmux" in joined or "poll #" in joined:
        return 2
    return 1


def format_progress_text(
    name: str,
    logs: Sequence[str],
    elapsed_sec: float,
    finished: Optional[bool] = None,
    node_label: str = "",
) -> str:
    is_deploy = "部署" in name
    stage = _infer_deploy_stage(logs, is_deploy)
    if finished is True:
        title_icon = "✅"
        tail_state = "已完成"
    elif finished is False:
        title_icon = "❌"
        tail_state = "已中止"
    else:
        title_icon = "⏳"
        tail_state = "执行中"

    lines = [
        f"<b>{title_icon} {esc(name)}</b>（{tail_state} · ⏱ {esc(format_duration(elapsed_sec))}）",
    ]
    if node_label:
        lines.append(f"📡 <b>执行节点</b>：<code>{esc(node_label)}</code>")
    lines.append("")

    if is_deploy:
        steps = [
            (1, "申请 / 接管云端 GPU 实例"),
            (2, "从云盘拉取权重并启动引擎"),
            (3, "打通服务器 8080 自愈隧道"),
        ]
        for idx, label in steps:
            if finished is True or stage > idx:
                mark = "✅"
            elif finished is False and stage == idx:
                mark = "❌"
            elif stage == idx:
                mark = "🔄"
            else:
                mark = "⬜"
            lines.append(f"{mark} {idx}. {label}")
        lines.append("")

    recent = list(logs)[-4:]
    if recent:
        clipped_lines = [ln[:140] for ln in recent]
        lines.append("<b>实时进展</b>")
        lines.append(f"<pre>{esc(chr(10).join(clipped_lines))}</pre>")
    else:
        lines.append("<i>正在初始化任务，请稍候…</i>")

    return "\n".join(lines)


class IdleWatchdog:
    """Pure state machine for long-idle cloud GPU reminders (no auto-stop)."""

    def __init__(self, warn_mins: int = 60, snooze_mins: int = 60) -> None:
        self.warn_secs = max(0, int(warn_mins)) * 60
        self.snooze_secs = max(1, int(snooze_mins)) * 60
        self.idle_since: Optional[float] = None
        self.warned = False
        self.snooze_until = 0.0
        self._lock = threading.Lock()

    def reset(self) -> None:
        with self._lock:
            self.idle_since = None
            self.warned = False
            self.snooze_until = 0.0

    def snooze(self, now: Optional[float] = None, duration_secs: Optional[int] = None) -> None:
        t = time.monotonic() if now is None else float(now)
        dur = self.snooze_secs if duration_secs is None else max(60, int(duration_secs))
        with self._lock:
            self.idle_since = t
            self.warned = False
            self.snooze_until = t + dur

    def evaluate(
        self,
        status: Dict[str, Any],
        task_running: bool,
        now: Optional[float] = None,
    ) -> Tuple[bool, int]:
        t = time.monotonic() if now is None else float(now)
        with self._lock:
            if self.warn_secs <= 0:
                return False, 0
            if task_running:
                self.idle_since = None
                self.warned = False
                return False, 0

            active = status.get("active_assignments")
            if active is None:
                return False, 0
            if int(active) <= 0:
                self.idle_since = None
                self.warned = False
                self.snooze_until = 0.0
                return False, 0

            is_idle: Optional[bool] = None
            if status.get("http_online"):
                req = status.get("requests_running")
                if req is not None:
                    is_idle = int(req) == 0
                else:
                    util = parse_gpu_utilization_pct(status.get("vram", ""))
                    if util is not None:
                        is_idle = util <= 5.0
            else:
                util = parse_gpu_utilization_pct(status.get("vram", ""))
                if util is not None:
                    is_idle = util <= 5.0

            if is_idle is None:
                return False, 0
            if not is_idle:
                self.idle_since = None
                self.warned = False
                return False, 0

            if self.idle_since is None:
                self.idle_since = t
            elapsed = max(0.0, t - self.idle_since)
            idle_mins = int(elapsed // 60)
            if t < self.snooze_until:
                return False, idle_mins
            if elapsed >= self.warn_secs and not self.warned:
                self.warned = True
                return True, max(1, idle_mins)
            return False, idle_mins


class RemoteNodeClient:
    """Secure SSH-over-loopback HTTP client for remote relay worker nodes."""

    def __init__(self, ssh_bin: str = "") -> None:
        self.ssh_bin = ssh_bin or shutil.which("ssh") or "ssh"

    def _ssh_curl_json(
        self,
        node: RelayNode,
        method: str,
        api_path: str,
        payload: Optional[Dict[str, Any]] = None,
        timeout_sec: int = 25,
    ) -> Dict[str, Any]:
        url = f"http://127.0.0.1:{node.web_port}{api_path}"
        if method == "POST":
            body = json.dumps(payload or {}, ensure_ascii=False)
            cmd = (
                f"curl -sS --max-time {max(5, timeout_sec - 4)} -X POST "
                f"-H 'Content-Type: application/json' -d {shlex.quote(body)} {shlex.quote(url)}"
            )
        else:
            cmd = f"curl -sS --max-time {max(5, timeout_sec - 4)} {shlex.quote(url)}"
        proc = subprocess.run(
            [
                self.ssh_bin,
                "-o", "BatchMode=yes",
                "-o", "ConnectTimeout=6",
                "-o", "StrictHostKeyChecking=accept-new",
                node.ssh_target,
                cmd,
            ],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=timeout_sec + 5,
        )
        if proc.returncode != 0:
            err = (proc.stderr or proc.stdout or f"exit={proc.returncode}").strip()
            raise RuntimeError(f"连接远端节点 {node.node_id} 失败: {err[:200]}")
        out = (proc.stdout or "").strip()
        if not out.startswith("{"):
            raise RuntimeError(f"远端节点 {node.node_id} 返回非 JSON 响应: {out[:160]}")
        return json.loads(out)

    def fetch_status_envelope(self, node: RelayNode, skip_cloud: bool = False) -> Dict[str, Any]:
        flag = "1" if skip_cloud else "0"
        return self._ssh_curl_json(node, "GET", f"/api/status?skip_cloud={flag}", timeout_sec=10 if skip_cloud else 35)

    def post_action(self, node: RelayNode, api_path: str, payload: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
        return self._ssh_curl_json(node, "POST", api_path, payload=payload or {}, timeout_sec=18)

    def run_remote_job(
        self,
        node: RelayNode,
        api_path: str,
        payload: Dict[str, Any],
        sink: List[str],
        max_wait_sec: int = 1800,
    ) -> None:
        resp = self.post_action(node, api_path, payload)
        if not resp.get("ok"):
            raise RuntimeError(resp.get("error") or resp.get("message") or f"远端 {api_path} 触发失败")
        sink.append(f"[{time.strftime('%H:%M:%S')}] 已在节点 {node.display_title} 触发远端任务 ({api_path})")

        cursor = 0
        deadline = time.monotonic() + max_wait_sec
        saw_running = False
        last_logs: List[str] = []
        while time.monotonic() < deadline:
            time.sleep(4)
            try:
                env = self.fetch_status_envelope(node, skip_cloud=True)
            except Exception as exc:
                sink.append(f"[{time.strftime('%H:%M:%S')}] [WARN] 轮询 {node.node_id} 暂断: {exc}")
                continue
            rlogs = env.get("logs") or []
            if len(rlogs) < cursor:
                cursor = 0
            for ln in rlogs[cursor:]:
                sink.append(str(ln))
            cursor = len(rlogs)
            last_logs = [str(x) for x in rlogs]
            if env.get("task_running"):
                saw_running = True
                continue
            if saw_running or last_logs:
                break

        for ln in reversed(last_logs[-6:]):
            if "✕ 任务失败:" in ln:
                raise RuntimeError(ln.split("✕ 任务失败:", 1)[1].strip())
        if time.monotonic() >= deadline:
            raise TimeoutError(f"等待远端节点 {node.node_id} 任务完成超时。")


class TelegramClient:
    def __init__(self, token: str, tg_proxy: str = "") -> None:
        tok = (token or "").strip()
        if not tok or ":" not in tok:
            raise ValueError("必须通过 --bot-token 或环境变量 TG_BOT_TOKEN 提供有效的 Telegram Bot Token")
        self._base = f"https://api.telegram.org/bot{tok}"
        if tg_proxy.strip():
            p = tg_proxy.strip()
            self._opener = urllib.request.build_opener(
                urllib.request.ProxyHandler({"http": p, "https": p})
            )
        else:
            self._opener = urllib.request.build_opener()

    def call(self, method: str, payload: Optional[Dict[str, Any]] = None, timeout: float = 35.0) -> Dict[str, Any]:
        url = f"{self._base}/{method}"
        body = json.dumps(payload or {}, ensure_ascii=False).encode("utf-8")
        req = urllib.request.Request(
            url,
            data=body,
            headers={"Content-Type": "application/json; charset=utf-8"},
            method="POST",
        )
        try:
            with self._opener.open(req, timeout=timeout) as resp:
                raw = resp.read().decode("utf-8", errors="replace")
                data = json.loads(raw)
                if not data.get("ok"):
                    raise RuntimeError(f"Telegram API {method} error: {data}")
                return data
        except urllib.error.HTTPError as exc:
            err_body = exc.read().decode("utf-8", errors="replace") if exc.fp else str(exc)
            raise RuntimeError(redact_token(f"Telegram HTTP {exc.code} on {method}: {err_body}")) from None
        except Exception as exc:
            raise RuntimeError(redact_token(f"Telegram request failed on {method}: {exc}")) from None

    def send_message(
        self,
        chat_id: int,
        text: str,
        reply_markup: Optional[Dict[str, Any]] = None,
        parse_mode: Optional[str] = "HTML",
    ) -> Optional[int]:
        if len(text) > 3950:
            text = text[:3900] + "\n...(内容过长已截断)"
            parse_mode = None
        payload: Dict[str, Any] = {
            "chat_id": chat_id,
            "text": text,
            "disable_web_page_preview": True,
        }
        if parse_mode:
            payload["parse_mode"] = parse_mode
        if reply_markup is not None:
            payload["reply_markup"] = reply_markup
        try:
            res = self.call("sendMessage", payload, timeout=20.0)
        except Exception as exc:
            if parse_mode and "can't parse entities" in str(exc).lower():
                payload.pop("parse_mode", None)
                payload["text"] = re.sub(r"<[^>]+>", "", text)
                res = self.call("sendMessage", payload, timeout=20.0)
            else:
                raise
        result = res.get("result") or {}
        mid = result.get("message_id")
        return int(mid) if mid is not None else None

    def edit_message(
        self,
        chat_id: int,
        message_id: Optional[int],
        text: str,
        reply_markup: Optional[Dict[str, Any]] = None,
        parse_mode: Optional[str] = "HTML",
    ) -> bool:
        if not message_id:
            return False
        if len(text) > 3950:
            text = text[:3900] + "\n...(内容过长已截断)"
            parse_mode = None
        payload: Dict[str, Any] = {
            "chat_id": chat_id,
            "message_id": int(message_id),
            "text": text,
            "disable_web_page_preview": True,
        }
        if parse_mode:
            payload["parse_mode"] = parse_mode
        if reply_markup is not None:
            payload["reply_markup"] = reply_markup
        try:
            self.call("editMessageText", payload, timeout=20.0)
            return True
        except Exception as exc:
            low = str(exc).lower()
            if "message is not modified" in low:
                return True
            if parse_mode and "can't parse entities" in low:
                try:
                    payload.pop("parse_mode", None)
                    payload["text"] = re.sub(r"<[^>]+>", "", text)
                    self.call("editMessageText", payload, timeout=20.0)
                    return True
                except Exception:
                    return False
            return False

    def send_or_edit(
        self,
        chat_id: int,
        message_id: Optional[int],
        text: str,
        reply_markup: Optional[Dict[str, Any]] = None,
        parse_mode: Optional[str] = "HTML",
    ) -> Optional[int]:
        if message_id and self.edit_message(chat_id, message_id, text, reply_markup=reply_markup, parse_mode=parse_mode):
            return message_id
        return self.send_message(chat_id, text, reply_markup=reply_markup, parse_mode=parse_mode)

    def answer_callback(self, callback_id: str, text: str = "", show_alert: bool = False) -> None:
        if not callback_id:
            return
        try:
            payload: Dict[str, Any] = {"callback_query_id": callback_id, "text": text[:180]}
            if show_alert:
                payload["show_alert"] = True
            self.call("answerCallbackQuery", payload, timeout=10.0)
        except Exception:
            pass

    def register_commands(self) -> None:
        cmds = [
            {"command": "menu", "description": "打开算力遥控主面板"},
            {"command": "status", "description": "实时显存、续航、KV 热池与实例状态"},
            {"command": "start_g4", "description": "一键抢 G4 并部署满血 6M KV Infernix"},
            {"command": "start_auto", "description": "智能阶梯抢卡 (G4→H100→A100)"},
            {"command": "tunnel", "description": "由当前节点接管隧道（24h 保活防回收）"},
            {"command": "stop_tunnel", "description": "释放当前节点隧道让给电脑直连（保留卡）"},
            {"command": "node", "description": "轮换切换抢卡服务器节点（vps1 ↔ vps2）"},
            {"command": "connect", "description": "查看电脑端一键连接指引"},
            {"command": "logs", "description": "查看当前节点最近运行日志"},
            {"command": "stop", "description": "收工停卡防扣点（二次确认）"},
        ]
        try:
            self.call("setMyCommands", {"commands": cmds}, timeout=15.0)
        except Exception as exc:
            colab_relay.log_line(f"[WARN] 注册菜单命令失败（不影响使用）: {exc}")


def callback_toast_for_action(action: str, nodes: Optional[Sequence[RelayNode]] = None) -> str:
    if action.startswith("node:"):
        nid = action.split(":", 1)[1].strip()
        label = nid
        if nodes:
            for nd in nodes:
                if nd.node_id == nid:
                    label = nd.label
                    break
        return f"🌐 已切至 {label}，刷新状态中…"
    mapping = {
        "menu": "已返回主面板",
        "status": "🔍 正在刷新云端与隧道状态…",
        "start:G4": "🚀 启动抢 G4 满血部署…",
        "start:auto": "⚡ 启动智能阶梯抢卡…",
        "tunnel": "🔌 正在接管隧道至服务器端口保活…",
        "stop_tunnel": "🔓 正在释放服务器隧道（保留云端卡）…",
        "logs": "📜 加载运行日志…",
        "connect": "💻 显示电脑连接指引",
        "stop_ask": "⚠️ 请二次确认停卡",
        "stop_confirm": "🛑 正在停止隧道并销毁实例…",
        "snooze_idle": "🔕 已延后 1 小时提醒",
        "snooze_idle_6h": "🔕 已延后 6 小时提醒（继续保活）",
        "cancel": "已取消操作",
    }
    return mapping.get(action, "已收到指令")


class RelayBotRunner:
    def __init__(
        self,
        args: argparse.Namespace,
        client: TelegramClient,
        allowed_ids: Set[int],
        nodes: Optional[Sequence[RelayNode]] = None,
        remote_client: Optional[RemoteNodeClient] = None,
    ) -> None:
        self.args = args
        self.client = client
        self.allowed_ids = allowed_ids
        self.nodes: List[RelayNode] = list(nodes) if nodes else parse_relay_nodes(getattr(args, "nodes", ""))
        self.remote = remote_client or RemoteNodeClient()
        self._selected_node_by_chat: Dict[int, str] = {}
        self.lock = threading.Lock()
        self.task_running = False
        self.task_name = ""
        self.task_node_id = ""
        self.logs: collections.deque = collections.deque(maxlen=120)
        self._last_status: Optional[Dict[str, Any]] = None
        warn_mins = int(getattr(args, "idle_warn_mins", 60))
        check_secs = int(getattr(args, "idle_check_secs", 300))
        self.idle_watchdog = IdleWatchdog(warn_mins=warn_mins, snooze_mins=60)
        self._idle_check_secs = max(30, check_secs)
        self._idle_thread_started = False

    def get_active_node(self, chat_id: int) -> RelayNode:
        chosen = self._selected_node_by_chat.get(chat_id)
        if chosen:
            for nd in self.nodes:
                if nd.node_id == chosen:
                    return nd
        return self.nodes[0]

    def set_active_node(self, chat_id: int, node_id: str) -> Optional[RelayNode]:
        for nd in self.nodes:
            if nd.node_id == node_id:
                self._selected_node_by_chat[chat_id] = nd.node_id
                return nd
        return None

    def cycle_active_node(self, chat_id: int) -> RelayNode:
        if len(self.nodes) <= 1:
            return self.nodes[0]
        cur = self.get_active_node(chat_id)
        idx = next((i for i, n in enumerate(self.nodes) if n.node_id == cur.node_id), 0)
        nxt = self.nodes[(idx + 1) % len(self.nodes)]
        self._selected_node_by_chat[chat_id] = nxt.node_id
        return nxt

    def _node_label_for_ui(self, node: RelayNode) -> str:
        return node.display_title if len(self.nodes) > 1 else ""

    def _main_kb(self, chat_id: int, tunnel_active: bool = False) -> Dict[str, Any]:
        node = self.get_active_node(chat_id)
        return build_main_keyboard(
            tunnel_active=tunnel_active,
            nodes=self.nodes if len(self.nodes) > 1 else None,
            active_node_id=node.node_id,
        )

    def _collect_node_status(self, node: RelayNode, skip_cloud: bool = False) -> Tuple[Dict[str, Any], bool, str, List[str]]:
        if node.is_local:
            st = colab_relay.collect_status(
                self.args.session,
                self.args.bind,
                self.args.local_port,
                self.args.colab_bin,
                self.args.proxy,
                skip_cloud=skip_cloud,
            )
            with self.lock:
                running = self.task_running and (self.task_node_id == node.node_id or not self.task_node_id)
                tname = self.task_name if running else ""
            return st, running, tname, list(self.logs)
        env = self.remote.fetch_status_envelope(node, skip_cloud=skip_cloud)
        st = env.get("status") or {}
        return st, bool(env.get("task_running")), str(env.get("task_name") or ""), [str(x) for x in (env.get("logs") or [])]

    def _stop_node_tunnel(self, node: RelayNode) -> int:
        if node.is_local:
            return colab_relay.stop_local_tunnel()
        resp = self.remote.post_action(node, "/api/stop-tunnel", {})
        return int(resp.get("stopped") or 0)

    def _release_other_nodes_tunnels(self, keep_node: Optional[RelayNode], sink: Optional[List[str]] = None) -> None:
        for nd in self.nodes:
            if keep_node is not None and nd.node_id == keep_node.node_id:
                continue
            try:
                stopped = self._stop_node_tunnel(nd)
                if stopped > 0 and sink is not None:
                    sink.append(f"[{time.strftime('%H:%M:%S')}] 已先释放另一节点 {nd.node_id} 隧道防互踢 (count={stopped})")
            except Exception as exc:
                if sink is not None:
                    sink.append(f"[{time.strftime('%H:%M:%S')}] [WARN] 释放节点 {nd.node_id} 隧道跳过: {exc}")

    def _start_idle_monitor(self) -> None:
        if self._idle_thread_started or self.idle_watchdog.warn_secs <= 0:
            return
        self._idle_thread_started = True
        colab_relay.log_line(
            f"已启用云端长时闲置防烧钱提醒（阈值={self.idle_watchdog.warn_secs // 60} 分钟，巡检间隔={self._idle_check_secs}s，仅提醒不自动停卡）"
        )

        def _loop() -> None:
            while True:
                time.sleep(self._idle_check_secs)
                try:
                    with self.lock:
                        running = self.task_running
                    if running:
                        self.idle_watchdog.evaluate({}, True)
                        continue
                    st = colab_relay.collect_status(
                        self.args.session,
                        self.args.bind,
                        self.args.local_port,
                        self.args.colab_bin,
                        self.args.proxy,
                        skip_cloud=False,
                    )
                    # 若当前主节点未连隧道但其他远端节点在线，顺带检查其 requests_running
                    if not st.get("http_online") and len(self.nodes) > 1:
                        for nd in self.nodes:
                            if nd.is_local:
                                continue
                            try:
                                r_st, r_run, _, _ = self._collect_node_status(nd, skip_cloud=True)
                                if r_run:
                                    running = True
                                    break
                                if r_st.get("http_online"):
                                    st["http_online"] = True
                                    st["requests_running"] = r_st.get("requests_running")
                                    break
                            except Exception:
                                pass
                    self._last_status = st
                    with self.lock:
                        running_after = self.task_running or running
                    should_warn, idle_mins = self.idle_watchdog.evaluate(st, running_after)
                    if should_warn:
                        msg = format_idle_warning_text(st, idle_mins)
                        kb = build_idle_warn_keyboard()
                        for cid in sorted(self.allowed_ids):
                            try:
                                self.client.send_message(cid, msg, reply_markup=kb)
                            except Exception as exc:
                                colab_relay.log_line(f"[WARN] 发送闲置提醒至 chat_id={cid} 失败: {redact_token(str(exc))}")
                except Exception as exc:
                    colab_relay.log_line(f"[WARN] 闲置看门狗巡检异常（不影响主服务）: {redact_token(str(exc))}")

        threading.Thread(target=_loop, daemon=True).start()

    def is_authorized(self, chat_id: Optional[int]) -> bool:
        return chat_id is not None and int(chat_id) in self.allowed_ids

    def _start_bg(
        self,
        chat_id: int,
        node: RelayNode,
        name: str,
        fn: Any,
        source_message_id: Optional[int] = None,
        show_connect_tip: bool = False,
    ) -> None:
        with self.lock:
            if self.task_running:
                busy_txt = (
                    f"<b>⚠️ 已有任务正在运行</b>\n"
                    f"• 当前任务：<code>{esc(self.task_name)}</code>（节点 <code>{esc(self.task_node_id)}</code>）\n"
                    f"• 为防同账号 412 或双倍扣点，请等待完成后再发起新操作。"
                )
                self.client.send_or_edit(chat_id, source_message_id, busy_txt, reply_markup=build_subpage_keyboard("logs"))
                return
            self.task_running = True
            self.task_name = name
            self.task_node_id = node.node_id
            self.logs.clear()

        node_ui = self._node_label_for_ui(node)
        started_at = time.monotonic()
        init_txt = format_progress_text(name, [], 0.0, finished=None, node_label=node_ui)
        progress_mid = self.client.send_or_edit(chat_id, source_message_id, init_txt, reply_markup=None)

        def worker() -> None:
            last_push = [time.monotonic()]
            milestone_kw = ("抢卡成功", "复用已有", "已接管", "云端部署 tmux", "部署就绪", "本机隧道就绪", "收工停卡完成", "触发远端任务")

            class TgSink(list):
                def append(self, item: str) -> None:
                    super().append(item)
                    self_logs.append(item)
                    now = time.monotonic()
                    if any(k in item for k in milestone_kw) or (now - last_push[0] >= 12.0):
                        last_push[0] = now
                        try:
                            card = format_progress_text(name, self_logs, now - started_at, finished=None, node_label=node_ui)
                            client.edit_message(chat_id, progress_mid, card, reply_markup=None)
                        except Exception:
                            pass

            self_logs = self.logs
            client = self.client
            try:
                sink = TgSink()
                fn(sink)
                elapsed = time.monotonic() - started_at
                st, _, _, _ = self._collect_node_status(node, skip_cloud=False)
                self._last_status = st
                if "收工停卡" in name:
                    self.idle_watchdog.reset()

                done_card = format_progress_text(name, self_logs, elapsed, finished=True, node_label=node_ui)
                client.edit_message(chat_id, progress_mid, done_card, reply_markup=None)

                summary = format_status_text(st, False, "", node_label=node_ui)
                tip = (
                    "\n\n💡 <i>服务器隧道已拉通 24h 保活防回收；回到电脑点「静默启动 / 重连隧道」会自动释放服务器隧道并优先切回本机直连。</i>"
                    if (show_connect_tip and st.get("http_online"))
                    else ""
                )
                tun_active = bool(st.get("http_online") or st.get("tunnel_alive"))
                client.send_message(
                    chat_id,
                    f"<b>✅ {esc(name)} 已完成</b>（用时 {esc(format_duration(elapsed))}）\n\n{summary}{tip}",
                    reply_markup=self._main_kb(chat_id, tunnel_active=tun_active),
                )
            except Exception as exc:
                elapsed = time.monotonic() - started_at
                err_txt = redact_token(str(exc))
                self.logs.append(f"✕ {err_txt}")
                try:
                    fail_card = format_progress_text(name, self_logs, elapsed, finished=False, node_label=node_ui)
                    client.edit_message(chat_id, progress_mid, fail_card, reply_markup=None)
                    client.send_message(
                        chat_id,
                        f"<b>❌ {esc(name)} 失败</b>（用时 {esc(format_duration(elapsed))}）\n\n"
                        f"<b>原因</b>\n<pre>{esc(err_txt[:1500])}</pre>",
                        reply_markup=self._main_kb(chat_id, tunnel_active=False),
                    )
                except Exception:
                    pass
            finally:
                with self.lock:
                    self.task_running = False
                    self.task_name = ""
                    self.task_node_id = ""

        threading.Thread(target=worker, daemon=True).start()

    def _run_start_gpu(self, chat_id: int, gpu: str, source_message_id: Optional[int] = None) -> None:
        node = self.get_active_node(chat_id)
        label = "抢 G4 满血部署" if gpu.upper() == "G4" else f"智能阶梯抢机部署 ({gpu})"

        def _job(sink: List[str]) -> None:
            self._release_other_nodes_tunnels(node, sink)
            if node.is_local:
                a = argparse.Namespace(**vars(self.args))
                a.gpu = gpu
                colab_relay.deploy_infernix_cloud(a, sink)
                colab_relay.spawn_detached_tunnel(a, sink)
            else:
                self.remote.run_remote_job(node, "/api/start", {"gpu": gpu}, sink)

        self._start_bg(chat_id, node, label, _job, source_message_id=source_message_id, show_connect_tip=True)

    def _send_status(self, chat_id: int, source_message_id: Optional[int] = None) -> None:
        node = self.get_active_node(chat_id)
        node_ui = self._node_label_for_ui(node)
        node_line = f"📡 <b>当前节点</b>：<code>{esc(node_ui)}</code>\n" if node_ui else ""
        loading_txt = (
            f"<b>🔍 正在刷新算力状态…</b>  <code>{esc(format_now_local())}</code>\n"
            f"{node_line}"
            "<i>正在查询云端显存、余额、KV 热池与隧道健康度，请稍候 2–5 秒。</i>"
        )
        target_mid = self.client.send_or_edit(
            chat_id, source_message_id, loading_txt, reply_markup=self._main_kb(chat_id, tunnel_active=False)
        )

        def _job() -> None:
            try:
                st, running, name, _ = self._collect_node_status(node, skip_cloud=False)
                self._last_status = st
                tun_active = bool(st.get("http_online") or st.get("tunnel_alive"))
                self.client.send_or_edit(
                    chat_id,
                    target_mid,
                    format_status_text(st, running, name, node_label=node_ui),
                    reply_markup=self._main_kb(chat_id, tunnel_active=tun_active),
                )
            except Exception as exc:
                self.client.send_or_edit(
                    chat_id,
                    target_mid,
                    f"<b>❌ 查询节点 {esc(node.display_title)} 状态失败</b>\n<pre>{esc(redact_token(str(exc))[:1200])}</pre>",
                    reply_markup=self._main_kb(chat_id, tunnel_active=False),
                )

        threading.Thread(target=_job, daemon=True).start()

    def _send_logs(self, chat_id: int, source_message_id: Optional[int] = None) -> None:
        node = self.get_active_node(chat_id)
        node_ui = self._node_label_for_ui(node)

        def _job() -> None:
            try:
                if node.is_local:
                    tail = list(self.logs)[-25:]
                else:
                    _, _, _, rlogs = self._collect_node_status(node, skip_cloud=True)
                    tail = rlogs[-25:]
                node_hdr = f" · <code>{esc(node_ui)}</code>" if node_ui else ""
                if tail:
                    body = "\n".join(tail)
                    if len(body) > 3200:
                        body = "...(较早日志已折叠)\n" + body[-3150:]
                    txt = (
                        f"<b>📜 最近运行日志</b>（{len(tail)} 条{node_hdr} · <code>{esc(format_now_local())}</code>）\n\n"
                        f"<pre>{esc(body)}</pre>"
                    )
                else:
                    txt = (
                        f"<b>📜 最近运行日志</b>（{esc(node_ui or node.node_id)} · <code>{esc(format_now_local())}</code>）\n\n"
                        "<i>暂无任务执行日志。发起抢卡、接管隧道或停卡后，这里会保留明细。</i>"
                    )
                self.client.send_or_edit(chat_id, source_message_id, txt, reply_markup=build_subpage_keyboard("logs"))
            except Exception as exc:
                self.client.send_or_edit(
                    chat_id,
                    source_message_id,
                    f"<b>❌ 读取节点 {esc(node.display_title)} 日志失败</b>\n<pre>{esc(redact_token(str(exc))[:1200])}</pre>",
                    reply_markup=build_subpage_keyboard("logs"),
                )

        threading.Thread(target=_job, daemon=True).start()

    def handle_action(self, chat_id: int, action: str, source_message_id: Optional[int] = None) -> None:
        if action.startswith("node:"):
            target_id = action.split(":", 1)[1].strip()
            nd = self.set_active_node(chat_id, target_id)
            if nd is not None:
                self._send_status(chat_id, source_message_id=source_message_id)
            return

        if action == "/node":
            self.cycle_active_node(chat_id)
            self._send_status(chat_id, source_message_id=None)
            return

        node = self.get_active_node(chat_id)
        if action in ("/start", "/menu", "/help", "menu"):
            warn_mins = self.idle_watchdog.warn_secs // 60
            self.client.send_or_edit(
                chat_id,
                source_message_id if action == "menu" else None,
                format_welcome_text(warn_mins, active_node=node, node_count=len(self.nodes)),
                reply_markup=self._main_kb(chat_id, tunnel_active=False),
            )
        elif action in ("/status", "status"):
            self._send_status(chat_id, source_message_id=source_message_id if action == "status" else None)
        elif action in ("/start_g4", "start:G4"):
            self._run_start_gpu(chat_id, "G4", source_message_id=None)
        elif action in ("/start_auto", "start:auto"):
            self._run_start_gpu(chat_id, "auto", source_message_id=None)
        elif action in ("/tunnel", "tunnel"):
            def _tun_job(sink: List[str]) -> None:
                self._release_other_nodes_tunnels(node, sink)
                if node.is_local:
                    colab_relay.spawn_detached_tunnel(self.args, sink)
                else:
                    self.remote.run_remote_job(node, "/api/tunnel", {}, sink)

            self._start_bg(
                chat_id,
                node,
                "接管隧道至服务器端口（24h 保活）",
                _tun_job,
                source_message_id=None,
                show_connect_tip=True,
            )
        elif action in ("/stop_tunnel", "stop_tunnel"):
            def _release_job() -> None:
                try:
                    stopped = self._stop_node_tunnel(node)
                    st, running, name, _ = self._collect_node_status(node, skip_cloud=False)
                    self._last_status = st
                    node_ui = self._node_label_for_ui(node)
                    hdr = f"<b>🔓 已释放节点 {esc(node.display_title)} 隧道</b>（保留云端显卡 · 清理进程组 {stopped}）\n<i>现在可在电脑控制台直接本机直连，绝不互踢。</i>\n\n"
                    self.client.send_or_edit(
                        chat_id,
                        source_message_id if action == "stop_tunnel" else None,
                        hdr + format_status_text(st, running, name, node_label=node_ui),
                        reply_markup=self._main_kb(chat_id, tunnel_active=False),
                    )
                except Exception as exc:
                    self.client.send_or_edit(
                        chat_id,
                        source_message_id if action == "stop_tunnel" else None,
                        f"<b>❌ 释放节点 {esc(node.display_title)} 隧道失败</b>\n<pre>{esc(redact_token(str(exc))[:1200])}</pre>",
                        reply_markup=self._main_kb(chat_id, tunnel_active=False),
                    )
            threading.Thread(target=_release_job, daemon=True).start()
        elif action in ("/connect", "connect"):
            self.client.send_or_edit(
                chat_id,
                source_message_id if action == "connect" else None,
                format_connect_guide_text(self.args.local_port, active_node=node),
                reply_markup=build_subpage_keyboard("connect"),
            )
        elif action in ("/logs", "logs"):
            self._send_logs(chat_id, source_message_id=source_message_id if action == "logs" else None)
        elif action in ("/stop", "stop_ask"):
            self.client.send_or_edit(
                chat_id,
                source_message_id if action == "stop_ask" else None,
                format_stop_confirm_text(self._last_status, active_node=node),
                reply_markup=build_stop_confirm_keyboard(),
            )
        elif action == "stop_confirm":
            def _stop_job(sink: List[str]) -> None:
                self._release_other_nodes_tunnels(node, sink)
                if node.is_local:
                    colab_relay.stop_all_cloud(self.args.session, self.args.colab_bin, self.args.proxy, sink)
                else:
                    self.remote.run_remote_job(node, "/api/stop", {}, sink)

            self._start_bg(
                chat_id,
                node,
                "收工停卡防扣点",
                _stop_job,
                source_message_id=source_message_id,
                show_connect_tip=False,
            )
        elif action in ("snooze_idle", "snooze_idle_6h"):
            hrs = 6 if action == "snooze_idle_6h" else 1
            self.idle_watchdog.snooze(duration_secs=hrs * 3600)
            tz, label = get_display_tz()
            next_dt = datetime.datetime.now(tz) + datetime.timedelta(hours=hrs)
            self.client.send_or_edit(
                chat_id,
                source_message_id,
                f"<b>🔕 已延后 {hrs} 小时提醒</b>\n"
                f"若云端 GPU 仍持续闲置，将在 <code>{next_dt.strftime('%H:%M')} {esc(label)}</code> 后再次提醒（继续保活不自动停卡）。",
                reply_markup=self._main_kb(chat_id, tunnel_active=bool((self._last_status or {}).get("http_online") or (self._last_status or {}).get("tunnel_alive"))),
            )
        elif action == "cancel":
            warn_mins = self.idle_watchdog.warn_secs // 60
            self.client.send_or_edit(
                chat_id,
                source_message_id,
                "<b>✅ 已取消操作</b>\n\n" + format_welcome_text(warn_mins, active_node=node, node_count=len(self.nodes)),
                reply_markup=self._main_kb(chat_id, tunnel_active=False),
            )

    def poll_forever(self) -> int:
        self.client.register_commands()
        self._start_idle_monitor()
        offset = 0
        # 启动时跳过积压的离线旧消息，防止重启后重复触发历史抢卡
        try:
            init = self.client.call("getUpdates", {"timeout": 0, "limit": 100}, timeout=15.0)
            old_updates = init.get("result") or []
            if old_updates:
                offset = int(old_updates[-1]["update_id"]) + 1
                colab_relay.log_line(f"已跳过 {len(old_updates)} 条启动前历史消息 (next offset={offset})")
        except Exception as exc:
            colab_relay.log_line(f"[WARN] 初始化清队列失败（将继续轮询）: {exc}")

        node_summary = ", ".join(f"{n.node_id}({'local' if n.is_local else n.ssh_target})" for n in self.nodes)
        colab_relay.log_line(f"Telegram 机器人已就绪，允许的 Chat ID 白名单数: {len(self.allowed_ids)} | 节点池: {node_summary}")
        backoff = [3, 5, 10]
        b_idx = 0
        while True:
            try:
                res = self.client.call(
                    "getUpdates",
                    {"offset": offset, "timeout": 25, "allowed_updates": ["message", "callback_query"]},
                    timeout=35.0,
                )
                b_idx = 0
                for upd in res.get("result") or []:
                    offset = max(offset, int(upd["update_id"]) + 1)
                    if "callback_query" in upd:
                        cb = upd["callback_query"]
                        msg = cb.get("message") or {}
                        chat_id = (msg.get("chat") or {}).get("id")
                        msg_id = msg.get("message_id")
                        if not self.is_authorized(chat_id):
                            colab_relay.log_line(f"[SECURITY] 忽略未授权 callback chat_id={chat_id}")
                            continue
                        act = str(cb.get("data") or "").strip()
                        self.client.answer_callback(cb.get("id", ""), callback_toast_for_action(act, self.nodes))
                        self.handle_action(int(chat_id), act, source_message_id=int(msg_id) if msg_id is not None else None)
                    elif "message" in upd:
                        msg = upd["message"]
                        chat_id = (msg.get("chat") or {}).get("id")
                        if not self.is_authorized(chat_id):
                            colab_relay.log_line(f"[SECURITY] 忽略未授权消息 chat_id={chat_id}")
                            continue
                        text = str(msg.get("text") or "").strip().split()[0] if msg.get("text") else ""
                        if "@" in text:
                            text = text.split("@", 1)[0]
                        if text:
                            self.handle_action(int(chat_id), text, source_message_id=None)
            except KeyboardInterrupt:
                colab_relay.log_line("收到退出信号，Telegram 机器人停止。")
                return 0
            except Exception as exc:
                wait_s = backoff[b_idx]
                b_idx = min(b_idx + 1, len(backoff) - 1)
                colab_relay.log_line(f"[WARN] 轮询异常: {redact_token(str(exc))}，{wait_s}s 后重试")
                time.sleep(wait_s)


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="Google-g4 Telegram 机器人手机遥控端（零第三方依赖 · 支持多节点切换）")
    p.add_argument("--bot-token", default=os.environ.get("TG_BOT_TOKEN", ""), help="Telegram Bot Token（建议用环境变量 TG_BOT_TOKEN）")
    p.add_argument("--allowed-chat-ids", default=os.environ.get("TG_ALLOWED_CHAT_IDS", ""), help="允许的 Chat ID 白名单，逗号分隔（必填，环境变量 TG_ALLOWED_CHAT_IDS）")
    p.add_argument("--tg-proxy", default=os.environ.get("TG_PROXY", ""), help="可选 Telegram API 代理（海外 VPS 留空）")
    p.add_argument("--nodes", default=os.environ.get("TG_RELAY_NODES", ""), help="可选多节点池（如 vps1=VPS1 洛杉矶|local,vps2=VPS2 洛杉矶|vps2）")
    p.add_argument("--idle-warn-mins", type=int, default=int(os.environ.get("TG_IDLE_WARN_MINS", "60") or "60"), help="云端连续闲置防烧钱提醒阈值分钟数（默认 60，设为 0 关闭；仅提醒不自动停卡）")
    p.add_argument("--idle-check-secs", type=int, default=int(os.environ.get("TG_IDLE_CHECK_SECS", "300") or "300"), help="闲置看门狗低频巡检间隔秒数（默认 300）")
    colab_relay.add_common_args(p)
    colab_relay.add_deploy_args(p)
    return p


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    colab_relay.validate_bind_host(args.bind, args.i_understand_public_risk)
    allowed_ids = parse_allowed_chat_ids(args.allowed_chat_ids)
    nodes = parse_relay_nodes(args.nodes)
    client = TelegramClient(args.bot_token, tg_proxy=args.tg_proxy)
    runner = RelayBotRunner(args, client, allowed_ids, nodes=nodes)
    return runner.poll_forever()


if __name__ == "__main__":
    sys.exit(main())
