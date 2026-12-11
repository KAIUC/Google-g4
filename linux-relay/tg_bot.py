#!/usr/bin/env python3
"""Google-g4 Telegram Bot Controller (Zero third-party dependencies).

Uses Telegram Bot API Long Polling over HTTPS (outbound only, zero open ports).
Reuses `colab_relay.py` directly for one-tap GPU allocation, full 6M KV Infernix
deployment, tunnel healing, status inspection, and safe shutdown from mobile.
"""

import argparse
import collections
import json
import os
import re
import sys
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any, Dict, List, Optional, Set, Tuple

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import colab_relay  # noqa: E402


TOKEN_REDACT_RE = re.compile(r"bot\d+:[A-Za-z0-9_-]{10,}")


def redact_token(text: str) -> str:
    return TOKEN_REDACT_RE.sub("bot<REDACTED>", text or "")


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


def build_main_keyboard() -> Dict[str, Any]:
    return {
        "inline_keyboard": [
            [
                {"text": "🚀 抢 G4 满血部署", "callback_data": "start:G4"},
                {"text": "⚡ 智能阶梯 (G4→H100→A100)", "callback_data": "start:auto"},
            ],
            [
                {"text": "📊 查显存 / 余额 / KV 池", "callback_data": "status"},
                {"text": "🔌 仅重连隧道", "callback_data": "tunnel"},
            ],
            [
                {"text": "📜 查看最近日志", "callback_data": "logs"},
                {"text": "🛑 收工停卡防扣点", "callback_data": "stop_ask"},
            ],
        ]
    }


def build_stop_confirm_keyboard() -> Dict[str, Any]:
    return {
        "inline_keyboard": [
            [
                {"text": "✅ 确认立即停卡并销毁实例", "callback_data": "stop_confirm"},
                {"text": "❌ 取消", "callback_data": "cancel"},
            ]
        ]
    }


def build_idle_warn_keyboard() -> Dict[str, Any]:
    return {
        "inline_keyboard": [
            [
                {"text": "🛑 立即收工停卡", "callback_data": "stop_ask"},
                {"text": "🔕 1小时后再提醒", "callback_data": "snooze_idle"},
            ]
        ]
    }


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


def format_idle_warning_text(st: Dict[str, Any], idle_mins: int) -> str:
    bal = st.get("balance") or "--"
    rate = st.get("usage_rate") or "--"
    lines = [
        f"⏰ 云端 GPU 已连续闲置约 {idle_mins} 分钟（防烧钱提醒）",
        f"• 余额: {bal} | 扣点速率: {rate}",
    ]
    if st.get("vram"):
        lines.append(f"• 云端硬件: {st['vram']}")
    lines.append("• 仅温和提醒，绝不会自动停卡；如暂不使用可一键停卡省点。")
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

    def snooze(self, now: Optional[float] = None) -> None:
        t = time.monotonic() if now is None else float(now)
        with self._lock:
            self.idle_since = t
            self.warned = False
            self.snooze_until = t + self.snooze_secs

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


def format_status_text(st: Dict[str, Any], task_running: bool, task_name: str) -> str:
    http_tag = f"🟢 在线 ({st.get('model_id') or 'OK'})" if st.get("http_online") else "🔴 离线"
    tun_tag = f"ALIVE (PID={st.get('tunnel_pid')})" if st.get("tunnel_alive") else "DOWN"
    kv_used = st.get("kv_used_pages")
    kv_cap = st.get("kv_cap_pages")
    if kv_used is not None and kv_cap:
        kv_str = f"{kv_used:,}/{kv_cap:,} 页 ({kv_used / kv_cap * 100:.1f}%)"
    else:
        kv_str = "--"
    lines = [
        f"📊 Google-g4 状态 ({st.get('timestamp', '')})",
        f"• 当前任务: {'⏳ ' + task_name if task_running else '✅ 空闲'}",
        f"• 中转端口: {http_tag} | 隧道 {tun_tag}",
        f"• KV 热池: {kv_str} | running={st.get('requests_running') if st.get('requests_running') is not None else '--'}",
        f"• 云端实例: Active={st.get('active_assignments') if st.get('active_assignments') is not None else '--'} | 余额={st.get('balance') or '--'} | 速率={st.get('usage_rate') or '--'}",
    ]
    if st.get("vram"):
        ram = st.get("ram_avail_gib")
        ram_str = f" | RAM可用 {ram} GiB" if ram is not None else ""
        lines.append(f"• 云端硬件: {st['vram']}{ram_str}")
    for sess in st.get("cloud_sessions") or []:
        lines.append(f"• 会话: {sess.get('raw', '')}")
    if st.get("cloud_error"):
        lines.append(f"• 云端提示: {st['cloud_error']}")
    return "\n".join(lines)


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

    def send_message(self, chat_id: int, text: str, reply_markup: Optional[Dict[str, Any]] = None) -> None:
        clipped = text if len(text) <= 3900 else (text[:3860] + "\n...(已截断)")
        payload: Dict[str, Any] = {"chat_id": chat_id, "text": clipped}
        if reply_markup is not None:
            payload["reply_markup"] = reply_markup
        self.call("sendMessage", payload, timeout=20.0)

    def answer_callback(self, callback_id: str, text: str = "") -> None:
        try:
            self.call("answerCallbackQuery", {"callback_query_id": callback_id, "text": text[:180]}, timeout=10.0)
        except Exception:
            pass

    def register_commands(self) -> None:
        cmds = [
            {"command": "menu", "description": "打开一键控制面板按钮"},
            {"command": "status", "description": "查看显存、CU 余额与 KV 热池状态"},
            {"command": "start_g4", "description": "一键抢 G4 并部署满血 6M KV Infernix"},
            {"command": "start_auto", "description": "智能阶梯抢卡 (G4→H100→A100)"},
            {"command": "tunnel", "description": "仅重连服务器到 Colab 的 SSH 隧道"},
            {"command": "logs", "description": "查看最近运行日志"},
            {"command": "stop", "description": "收工停卡防扣点（需二次确认）"},
        ]
        try:
            self.call("setMyCommands", {"commands": cmds}, timeout=15.0)
        except Exception as exc:
            colab_relay.log_line(f"[WARN] 注册菜单命令失败（不影响使用）: {exc}")


class RelayBotRunner:
    def __init__(self, args: argparse.Namespace, client: TelegramClient, allowed_ids: Set[int]) -> None:
        self.args = args
        self.client = client
        self.allowed_ids = allowed_ids
        self.lock = threading.Lock()
        self.task_running = False
        self.task_name = ""
        self.logs: collections.deque = collections.deque(maxlen=120)
        warn_mins = int(getattr(args, "idle_warn_mins", 60))
        check_secs = int(getattr(args, "idle_check_secs", 300))
        self.idle_watchdog = IdleWatchdog(warn_mins=warn_mins, snooze_mins=60)
        self._idle_check_secs = max(30, check_secs)
        self._idle_thread_started = False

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
                    with self.lock:
                        running_after = self.task_running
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

    def _start_bg(self, chat_id: int, name: str, fn: Any) -> None:
        with self.lock:
            if self.task_running:
                self.client.send_message(chat_id, f"⚠️ 已有任务运行中：{self.task_name}，请稍候完成后再操作。")
                return
            self.task_running = True
            self.task_name = name
            self.logs.clear()

        self.client.send_message(chat_id, f"⏳ 已启动任务：{name}\n进度与最终结果将自动推送到此窗口。")

        def worker() -> None:
            last_push = [time.monotonic()]
            milestone_kw = ("抢卡成功", "复用已有", "已接管", "云端部署 tmux", "部署就绪", "本机隧道就绪", "收工停卡完成")

            class TgSink(list):
                def append(self, item: str) -> None:
                    super().append(item)
                    self_logs.append(item)
                    now = time.monotonic()
                    if any(k in item for k in milestone_kw) or (now - last_push[0] >= 45.0):
                        last_push[0] = now
                        try:
                            client.send_message(chat_id, f"📡 [{name}]\n{item}")
                        except Exception:
                            pass

            self_logs = self.logs
            client = self.client
            try:
                sink = TgSink()
                fn(sink)
                st = colab_relay.collect_status(
                    self.args.session, self.args.bind, self.args.local_port,
                    self.args.colab_bin, self.args.proxy, skip_cloud=False,
                )
                summary = format_status_text(st, False, "")
                client.send_message(
                    chat_id,
                    f"✅ 任务完成：{name}\n\n{summary}",
                    reply_markup=build_main_keyboard(),
                )
            except Exception as exc:
                err_txt = redact_token(str(exc))
                self.logs.append(f"✕ {err_txt}")
                try:
                    client.send_message(
                        chat_id,
                        f"❌ 任务失败：{name}\n原因：{err_txt}",
                        reply_markup=build_main_keyboard(),
                    )
                except Exception:
                    pass
            finally:
                with self.lock:
                    self.task_running = False
                    self.task_name = ""

        threading.Thread(target=worker, daemon=True).start()

    def _run_start_gpu(self, chat_id: int, gpu: str) -> None:
        def _job(sink: List[str]) -> None:
            a = argparse.Namespace(**vars(self.args))
            a.gpu = gpu
            colab_relay.deploy_infernix_cloud(a, sink)
            colab_relay.spawn_detached_tunnel(a, sink)

        self._start_bg(chat_id, f"一键抢机部署 ({gpu})", _job)

    def _send_status(self, chat_id: int) -> None:
        def _job() -> None:
            st = colab_relay.collect_status(
                self.args.session, self.args.bind, self.args.local_port,
                self.args.colab_bin, self.args.proxy, skip_cloud=False,
            )
            with self.lock:
                running, name = self.task_running, self.task_name
            self.client.send_message(
                chat_id,
                format_status_text(st, running, name),
                reply_markup=build_main_keyboard(),
            )

        threading.Thread(target=_job, daemon=True).start()

    def _send_logs(self, chat_id: int) -> None:
        tail = list(self.logs)[-25:]
        txt = "\n".join(tail) if tail else "暂无运行日志。"
        self.client.send_message(chat_id, f"📜 最近日志 ({len(tail)} 条)：\n{txt}")

    def handle_action(self, chat_id: int, action: str) -> None:
        if action in ("/start", "/menu", "/help", "menu"):
            self.client.send_message(
                chat_id,
                "🤖 Google-g4 手机遥控面板\n选择操作即可控制服务器抢机、重连隧道或收工停卡：",
                reply_markup=build_main_keyboard(),
            )
        elif action in ("/status", "status"):
            self.client.send_message(chat_id, "🔍 正在查询云端显存、余额与本地隧道状态...")
            self._send_status(chat_id)
        elif action in ("/start_g4", "start:G4"):
            self._run_start_gpu(chat_id, "G4")
        elif action in ("/start_auto", "start:auto"):
            self._run_start_gpu(chat_id, "auto")
        elif action in ("/tunnel", "tunnel"):
            self._start_bg(chat_id, "仅重连 Colab 隧道", lambda sink: colab_relay.spawn_detached_tunnel(self.args, sink))
        elif action in ("/logs", "logs"):
            self._send_logs(chat_id)
        elif action in ("/stop", "stop_ask"):
            self.client.send_message(
                chat_id,
                "⚠️ 确认要停止隧道并销毁云端全部 Colab 实例吗？（此操作将释放当前显存上下文并停止计费）",
                reply_markup=build_stop_confirm_keyboard(),
            )
        elif action == "stop_confirm":
            self._start_bg(
                chat_id,
                "收工停卡防扣点",
                lambda sink: colab_relay.stop_all_cloud(self.args.session, self.args.colab_bin, self.args.proxy, sink),
            )
        elif action == "snooze_idle":
            self.idle_watchdog.snooze()
            self.client.send_message(
                chat_id,
                "🔕 已延后提醒，如云端仍持续闲置将在 1 小时后再次提醒。",
                reply_markup=build_main_keyboard(),
            )
        elif action == "cancel":
            self.client.send_message(chat_id, "已取消操作。", reply_markup=build_main_keyboard())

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

        colab_relay.log_line(f"Telegram 机器人已就绪，允许的 Chat ID 白名单数: {len(self.allowed_ids)}")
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
                        if not self.is_authorized(chat_id):
                            colab_relay.log_line(f"[SECURITY] 忽略未授权 callback chat_id={chat_id}")
                            continue
                        self.client.answer_callback(cb.get("id", ""), "已收到指令")
                        self.handle_action(int(chat_id), str(cb.get("data") or "").strip())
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
                            self.handle_action(int(chat_id), text)
            except KeyboardInterrupt:
                colab_relay.log_line("收到退出信号，Telegram 机器人停止。")
                return 0
            except Exception as exc:
                wait_s = backoff[b_idx]
                b_idx = min(b_idx + 1, len(backoff) - 1)
                colab_relay.log_line(f"[WARN] 轮询异常: {redact_token(str(exc))}，{wait_s}s 后重试")
                time.sleep(wait_s)


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="Google-g4 Telegram 机器人手机遥控端（零第三方依赖）")
    p.add_argument("--bot-token", default=os.environ.get("TG_BOT_TOKEN", ""), help="Telegram Bot Token（建议用环境变量 TG_BOT_TOKEN）")
    p.add_argument("--allowed-chat-ids", default=os.environ.get("TG_ALLOWED_CHAT_IDS", ""), help="允许的 Chat ID 白名单，逗号分隔（必填，环境变量 TG_ALLOWED_CHAT_IDS）")
    p.add_argument("--tg-proxy", default=os.environ.get("TG_PROXY", ""), help="可选 Telegram API 代理（海外 VPS 留空）")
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
    client = TelegramClient(args.bot_token, tg_proxy=args.tg_proxy)
    runner = RelayBotRunner(args, client, allowed_ids)
    return runner.poll_forever()


if __name__ == "__main__":
    sys.exit(main())
