#!/usr/bin/env python3
"""Colab G4 Blackwell (sm_120a) deployer for SGLang + Cyber-Frost-35B-NVFP4 + DFlash2 + Vision.

Designed to run via: colab exec -s <session> (launched inside cloud tmux `deploy-cyberfrost`).
Features:
- Isolated uv venv at /content/sglang-venv (sgl-project/sglang main branch, cu130)
- High-speed HF Xet download of Blackfrost-AI/Cyber-Frost-35B-NVFP4 with shard + dflash2 verification
- DEPLOY_MODE=single (default, full 96GB G4) or coexist (keeps infernix on 18080 alive)
- Safe idle check on 127.0.0.1:<REMOTE_PORT>/slots before stopping old llama unless FORCE_STOP_BUSY=1
- Smooth process teardown with exact `=` tmux target names and 5s heartbeat logs
- 5MB log rotation before start + tee -a /content/sglang-work/serve.log
- Automatic fp8_e4m3 -> bf16 KV cache fallback and optional Infernix qwen4_exp.py secondary fallback
- Strict 127.0.0.1:<REMOTE_PORT> binding; preserves /content/llama-work and /content/infernix-work caches
"""

import glob
import json
import os
import shlex
import shutil
import subprocess
import sys
import time
from typing import Optional, Sequence
import urllib.error
import urllib.request
import zipfile


def _parse_int_env(name: str, default: str, min_value: Optional[int] = None) -> int:
    raw = (os.environ.get(name) or "").strip() or default
    try:
        value = int(raw)
    except ValueError as exc:
        raise ValueError(f"Environment variable {name} must be an integer, got {raw!r}") from exc
    if min_value is not None and value < min_value:
        raise ValueError(f"Environment variable {name} must be >= {min_value}, got {value}")
    return value


def _parse_optional_int_env(name: str, min_value: int = 1) -> Optional[int]:
    raw = (os.environ.get(name) or "").strip()
    if not raw:
        return None
    try:
        value = int(raw)
    except ValueError as exc:
        raise ValueError(f"Environment variable {name} must be an integer when set, got {raw!r}") from exc
    if value < min_value:
        raise ValueError(f"Environment variable {name} must be >= {min_value}, got {value}")
    return value


def _parse_optional_float_env(name: str, min_value: float = 0.1, max_value: float = 0.95) -> Optional[float]:
    raw = (os.environ.get(name) or "").strip()
    if not raw:
        return None
    try:
        value = float(raw)
    except ValueError as exc:
        raise ValueError(f"Environment variable {name} must be a float when set, got {raw!r}") from exc
    if value < min_value or value > max_value:
        raise ValueError(f"Environment variable {name} must be in [{min_value}, {max_value}], got {value}")
    return value


def _parse_choice_env(name: str, default: str, choices: Sequence[str]) -> str:
    raw = ((os.environ.get(name) or "").strip() or default).lower()
    if raw not in choices:
        raise ValueError(f"Environment variable {name} must be one of {list(choices)}, got {raw!r}")
    return raw


def _parse_bool_env(name: str, default: bool = False) -> bool:
    raw = (os.environ.get(name) or "").strip().lower()
    if not raw:
        return default
    return raw in ("1", "true", "yes", "on")


DEPLOY_MODE = _parse_choice_env("DEPLOY_MODE", "single", ("single", "coexist"))
REMOTE_PORT = _parse_int_env("REMOTE_PORT", "18081", min_value=1)
MODEL_ALIAS = (os.environ.get("MODEL_ALIAS") or "").strip() or "Cyber-Frost-35B"
PRIMARY_REPO = (os.environ.get("PRIMARY_REPO") or "").strip() or "Blackfrost-AI/Cyber-Frost-35B-NVFP4"
DFLASH_REPO = (os.environ.get("DFLASH_REPO") or "").strip() or "Blackfrost-AI/Cyber-Frost-35B-DFlash2"

SGLANG_MEM_FRACTION = _parse_optional_float_env("SGLANG_MEM_FRACTION", min_value=0.20, max_value=0.95)
SGLANG_KV_CACHE_DTYPE = _parse_choice_env("SGLANG_KV_CACHE_DTYPE", "fp8_e4m3", ("fp8_e4m3", "bf16", "auto"))
SGLANG_DRAFT_KV_DTYPE = _parse_choice_env("SGLANG_DRAFT_KV_DTYPE", "bf16", ("bf16", "fp8_e4m3", "auto"))
SGLANG_CONTEXT_LENGTH = _parse_optional_int_env("SGLANG_CONTEXT_LENGTH", min_value=4096)
SGLANG_DFLASH_BLOCK_SIZE = _parse_int_env("SGLANG_DFLASH_BLOCK_SIZE", "4", min_value=2)
SGLANG_ENABLE_DFLASH = _parse_bool_env("SGLANG_ENABLE_DFLASH", default=True)
SGLANG_PLE_OFFLOAD = _parse_bool_env("SGLANG_PLE_OFFLOAD", default=True)
FORCE_STOP_BUSY = _parse_bool_env("FORCE_STOP_BUSY", default=False)
ALLOW_INFERNIX_FALLBACK = _parse_bool_env("ALLOW_INFERNIX_FALLBACK", default=False)
READY_TIMEOUT_SEC = _parse_int_env("READY_TIMEOUT_SEC", "720", min_value=30)
GDRIVE_RCLONE_CONF = (os.environ.get("GDRIVE_RCLONE_CONF") or "").strip()
GDRIVE_REMOTE = (os.environ.get("GDRIVE_REMOTE") or "").strip() or "gdrive"
GDRIVE_ROOT = (os.environ.get("GDRIVE_ROOT") or "").strip().strip("/") or "Colab-Models"
RCLONE_VERSION = "v1.76.1"

WORK_DIR = "/content/sglang-work"
VENV_DIR = "/content/sglang-venv"
REPO_DIR = os.path.join(WORK_DIR, "sglang")
MODEL_DIR = os.path.join(WORK_DIR, "model")
DFLASH_DIR = os.path.join(MODEL_DIR, "dflash2")
LOG_FILE = os.path.join(WORK_DIR, "serve.log")
LOG_MAX_BYTES = 5 * 1024 * 1024
TMUX_SESSION = "cyberfrost"

INFERNIX_WORK_DIR = "/content/infernix-work"
INFERNIX_CONVERTER = os.path.join(INFERNIX_WORK_DIR, "Infernix", "tools", "convert", "qwen4_exp.py")
INFERNIX_BIN = os.path.join(INFERNIX_WORK_DIR, "dist", "bin", "infernix-serve")
INFERNIX_LIB = os.path.join(INFERNIX_WORK_DIR, "dist", "lib")
INFERNIX_OUT_DIR = os.path.join(WORK_DIR, "infernix-cyberfrost")


def run(cmd: str, check: bool = True, capture: bool = False, env: Optional[dict] = None):
    print(f"$ {cmd}", flush=True)
    return subprocess.run(
        cmd,
        shell=True,
        check=check,
        text=True,
        capture_output=capture,
        env=env,
    )


def gdrive_enabled() -> bool:
    return bool(GDRIVE_RCLONE_CONF and os.path.isfile(GDRIVE_RCLONE_CONF))


def ensure_rclone() -> Optional[str]:
    found = shutil.which("rclone")
    if found:
        return found
    try:
        url = f"https://github.com/rclone/rclone/releases/download/{RCLONE_VERSION}/rclone-{RCLONE_VERSION}-linux-amd64.zip"
        zip_path = "/tmp/rclone_sglang_auto.zip"
        subprocess.run(["curl", "-fsSL", "--retry", "3", url, "-o", zip_path], check=True)
        with zipfile.ZipFile(zip_path) as zf:
            for member in zf.namelist():
                if member.endswith("/rclone"):
                    with zf.open(member) as src, open("/usr/local/bin/rclone", "wb") as dst:
                        shutil.copyfileobj(src, dst)
                    break
        os.chmod("/usr/local/bin/rclone", 0o755)
        os.remove(zip_path)
        return "/usr/local/bin/rclone"
    except Exception as exc:
        print(f"[warn] Failed to install rclone for Google Drive pull ({exc}); will fall back.", flush=True)
        return None


def _gdrive_remote_path(rel_path: str) -> str:
    rel = rel_path.strip("/")
    return f"{GDRIVE_REMOTE}:{GDRIVE_ROOT}/{rel}" if rel else f"{GDRIVE_REMOTE}:{GDRIVE_ROOT}"


def gdrive_list_names(rel_dir: str) -> set[str]:
    if not gdrive_enabled():
        return set()
    rc_bin = ensure_rclone()
    if not rc_bin:
        return set()
    os.chmod(GDRIVE_RCLONE_CONF, 0o600)
    proc = subprocess.run(
        [rc_bin, "lsf", "--files-only", "--config", GDRIVE_RCLONE_CONF, _gdrive_remote_path(rel_dir)],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        return set()
    return {ln.strip() for ln in proc.stdout.splitlines() if ln.strip()}


def gdrive_copy(rel_src: str, local_dst: str, is_file: bool = False) -> bool:
    if not gdrive_enabled():
        return False
    rc_bin = ensure_rclone()
    if not rc_bin:
        return False
    os.chmod(GDRIVE_RCLONE_CONF, 0o600)
    remote_src = _gdrive_remote_path(rel_src)
    if is_file:
        os.makedirs(os.path.dirname(local_dst) or ".", exist_ok=True)
        cmd = [
            rc_bin, "copyto", remote_src, local_dst,
            "--config", GDRIVE_RCLONE_CONF,
            "--drive-chunk-size", "128M",
            "--stats", "15s", "--stats-one-line", "-v",
        ]
    else:
        os.makedirs(local_dst, exist_ok=True)
        cmd = [
            rc_bin, "copy", remote_src, local_dst,
            "--config", GDRIVE_RCLONE_CONF,
            "--drive-chunk-size", "128M",
            "--transfers", "4", "--checkers", "8", "--fast-list",
            "--stats", "15s", "--stats-one-line", "-v",
        ]
    print(f"=== [GDrive] Pulling {remote_src} -> {local_dst} ===", flush=True)
    t0 = time.time()
    proc = subprocess.run(cmd, check=False)
    if proc.returncode == 0:
        print(f"=== [GDrive] Pull complete in {time.time() - t0:.1f}s ===", flush=True)
        return True
    print(f"[warn] [GDrive] Pull failed (rc={proc.returncode}) for {remote_src}; will fall back.", flush=True)
    return False


def detect_gpu():
    try:
        out = subprocess.check_output(
            "nvidia-smi --query-gpu=name,compute_cap,memory.used,memory.total --format=csv,noheader,nounits",
            shell=True,
            text=True,
        ).strip()
    except subprocess.CalledProcessError as exc:
        raise RuntimeError(
            "No NVIDIA GPU detected (nvidia-smi failed). Ensure the Colab session has a GPU attached."
        ) from exc
    line = out.splitlines()[0]
    parts = [x.strip() for x in line.split(",")]
    return parts[0], parts[1], int(parts[2]), int(parts[3])


def detect_ram_gib():
    total_gib = 16.0
    avail_gib = 16.0
    try:
        with open("/proc/meminfo", "r", encoding="utf-8") as fh:
            for line in fh:
                if line.startswith("MemTotal:"):
                    total_gib = int(line.split()[1]) / 1048576.0
                elif line.startswith("MemAvailable:"):
                    avail_gib = int(line.split()[1]) / 1048576.0
    except (OSError, ValueError) as exc:
        print(f"[warn] Failed to read /proc/meminfo ({exc})", flush=True)
    return total_gib, avail_gib


def rotate_log(log_path: str, max_bytes: int = LOG_MAX_BYTES):
    if os.path.exists(log_path) and os.path.getsize(log_path) >= max_bytes:
        os.replace(log_path, f"{log_path}.1")
        print(f"[log] Rotated {log_path} (>= {max_bytes} bytes) -> {log_path}.1", flush=True)


def verify_sglang_cli(py_bin: str) -> tuple[bool, str]:
    if not os.path.isfile(py_bin):
        return False, f"python binary missing: {py_bin}"
    proc = subprocess.run(
        [py_bin, "-m", "sglang.launch_server", "--help"],
        text=True,
        capture_output=True,
        check=False,
    )
    out = (proc.stdout or "") + "\n" + (proc.stderr or "")
    if proc.returncode != 0:
        return False, f"launch_server --help failed (rc={proc.returncode}): {out[-600:]}"
    required = [
        "--speculative-algorithm",
        "DFLASH",
        "--reasoning-parser",
        "--tool-call-parser",
        "qwen4",
        "--ple-offload-embedding",
        "--enable-metrics",
    ]
    missing = [tok for tok in required if tok not in out]
    if missing:
        return False, f"sglang CLI missing required flags/choices: {missing}"
    return True, out


def ensure_sglang_qwen4_compat_patch():
    """Apply idempotent SGLang main compatibility fixes for Cyber-Frost-35B-NVFP4 + DFlash2:
    1) Allow 0-D scalar PLE weight_scale () to load into (1,) buffer.
    2) Capture [N, hidden_size] mixer_input into aux_hidden_states in Qwen4Exp decoder layers
       and propagate aux_hidden_states through Qwen4ExpModel/Qwen4ExpVLModel for DFLASH.
    """
    target_py = os.path.join(REPO_DIR, "python", "sglang", "srt", "models", "qwen4_exp.py")
    if not os.path.isfile(target_py):
        return
    with open(target_py, "r", encoding="utf-8") as fh:
        content = fh.read()
    original = content
    applied = []

    # Patch 1: 0-D scalar PLE weight_scale () -> (1,)
    if "if loaded_weight.numel() == buffer.numel():" not in content:
        old_p1 = (
            "        if buffer.shape != loaded_weight.shape:\n"
            "            raise ValueError(\n"
            '                f"Shape mismatch for {name}: expected {tuple(buffer.shape)}, "\n'
            '                f"got {tuple(loaded_weight.shape)}"\n'
            "            )\n"
        )
        new_p1 = (
            "        if buffer.shape != loaded_weight.shape:\n"
            "            if loaded_weight.numel() == buffer.numel():\n"
            "                loaded_weight = loaded_weight.reshape(buffer.shape)\n"
            "            else:\n"
            "                raise ValueError(\n"
            '                    f"Shape mismatch for {name}: expected {tuple(buffer.shape)}, "\n'
            '                    f"got {tuple(loaded_weight.shape)}"\n'
            "                )\n"
        )
        if old_p1 in content:
            content = content.replace(old_p1, new_p1, 1)
            applied.append("scalar_ple_weight_scale")

    # Patch 2a: capture mixer_input in _prepare_attn_stage when captured_last_layer_outputs is passed
    if "captured_last_layer_outputs.capture(out, owned=False)" not in content:
        old_p2a = (
            "    def _prepare_attn_stage(\n"
            "        self,\n"
            "        hidden_states: torch.Tensor,\n"
            "        forward_batch: ForwardBatch,\n"
            "        ple_batch: Optional[Union[_PLEBatch, _BreakablePLEBatch]],\n"
            "    ) -> torch.Tensor:\n"
            "        # The read runs inside prepare and reaches the PLE batch through the\n"
            "        # layer for the duration of that call.\n"
            "        if self.ple is None:\n"
            "            return self.attn_boundary.prepare(hidden_states, forward_batch)\n"
            "        self._ple_forward_batch, self._ple_batch = forward_batch, ple_batch\n"
            "        try:\n"
            "            return self.attn_boundary.prepare(hidden_states, forward_batch)\n"
            "        finally:\n"
            "            self._ple_forward_batch = self._ple_batch = None\n"
        )
        new_p2a = (
            "    def _prepare_attn_stage(\n"
            "        self,\n"
            "        hidden_states: torch.Tensor,\n"
            "        forward_batch: ForwardBatch,\n"
            "        ple_batch: Optional[Union[_PLEBatch, _BreakablePLEBatch]],\n"
            "        captured_last_layer_outputs: Optional[Any] = None,\n"
            "    ) -> torch.Tensor:\n"
            "        # The read runs inside prepare and reaches the PLE batch through the\n"
            "        # layer for the duration of that call.\n"
            "        if self.ple is None:\n"
            "            out = self.attn_boundary.prepare(hidden_states, forward_batch)\n"
            "        else:\n"
            "            self._ple_forward_batch, self._ple_batch = forward_batch, ple_batch\n"
            "            try:\n"
            "                out = self.attn_boundary.prepare(hidden_states, forward_batch)\n"
            "            finally:\n"
            "                self._ple_forward_batch = self._ple_batch = None\n"
            "        if captured_last_layer_outputs is not None:\n"
            "            captured_last_layer_outputs.capture(out, owned=False)\n"
            "        return out\n"
        )
        if old_p2a in content:
            content = content.replace(old_p2a, new_p2a, 1)
            applied.append("dflash_prepare_attn_capture")

    # Patch 2b: forward captured_last_layer_outputs in linear & attention decoder layers
    old_p2b = (
        "        hidden_states = self._prepare_attn_stage(\n"
        '            hidden_states, forward_batch, kwargs.get("ple_batch")\n'
        "        )\n"
    )
    new_p2b = (
        "        hidden_states = self._prepare_attn_stage(\n"
        '            hidden_states,\n'
        '            forward_batch,\n'
        '            kwargs.get("ple_batch"),\n'
        '            kwargs.get("captured_last_layer_outputs"),\n'
        "        )\n"
    )
    if old_p2b in content:
        content = content.replace(old_p2b, new_p2b)
        applied.append("dflash_layer_forward_pass")

    # Patch 2c: return aux_hidden_states alongside hc_hidden_states from Qwen4ExpModel & unpack in Qwen4ExpVLModel
    if "return hidden_states, hc_hidden_states, aux_hidden_states" not in content:
        old_p2c = (
            "        if not forward_batch.forward_mode.is_idle():\n"
            "            return hidden_states, hc_hidden_states\n"
        )
        new_p2c = (
            "        if not forward_batch.forward_mode.is_idle():\n"
            "            if len(aux_hidden_states) > 0:\n"
            "                return hidden_states, hc_hidden_states, aux_hidden_states\n"
            "            return hidden_states, hc_hidden_states\n"
        )
        if old_p2c in content:
            content = content.replace(old_p2c, new_p2c, 1)
            applied.append("dflash_model_return")

    if "if len(model_output) == 3:" not in content:
        old_p2d = (
            "        if isinstance(model_output, tuple):\n"
            "            hidden_states, self.last_hc_hidden_states = model_output\n"
            "            self.last_hc_hidden_states = self._captured_hc_hidden_states(\n"
            "                self.last_hc_hidden_states,\n"
            "                input_ids,\n"
            "                forward_batch,\n"
            "            )\n"
            "            return hidden_states\n"
        )
        new_p2d = (
            "        if isinstance(model_output, tuple):\n"
            "            if len(model_output) == 3:\n"
            "                hidden_states, self.last_hc_hidden_states, aux_hidden_states = model_output\n"
            "                self.last_hc_hidden_states = self._captured_hc_hidden_states(\n"
            "                    self.last_hc_hidden_states,\n"
            "                    input_ids,\n"
            "                    forward_batch,\n"
            "                )\n"
            "                return hidden_states, aux_hidden_states\n"
            "            hidden_states, second = model_output\n"
            "            if isinstance(second, AuxHiddenStateList):\n"
            "                return hidden_states, second\n"
            "            self.last_hc_hidden_states = self._captured_hc_hidden_states(\n"
            "                second,\n"
            "                input_ids,\n"
            "                forward_batch,\n"
            "            )\n"
            "            return hidden_states\n"
        )
        if old_p2d in content:
            content = content.replace(old_p2d, new_p2d, 1)
            applied.append("dflash_vl_unpack")

    # Patch 2e: do not clobber DFLASH aux hidden_states ([N, 5*2048]) with hc_hidden_states ([N, 4*2048])
    if "and not self.capture_aux_hidden_states" not in content:
        old_p2e = (
            "        hc_hidden_states = self.model.last_hc_hidden_states\n"
            "        if hc_hidden_states is not None and isinstance(output, LogitsProcessorOutput):\n"
            "            output.hidden_states = hc_hidden_states\n"
        )
        new_p2e = (
            "        hc_hidden_states = self.model.last_hc_hidden_states\n"
            "        if (\n"
            "            hc_hidden_states is not None\n"
            "            and not self.capture_aux_hidden_states\n"
            "            and isinstance(output, LogitsProcessorOutput)\n"
            "        ):\n"
            "            output.hidden_states = hc_hidden_states\n"
        )
        if old_p2e in content:
            content = content.replace(old_p2e, new_p2e, 1)
            applied.append("dflash_preserve_aux_output")

    if content != original:
        tmp_path = target_py + ".tmp"
        with open(tmp_path, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(content)
        os.replace(tmp_path, target_py)
        print(f"=== Applied idempotent qwen4_exp.py compat patches: {applied} ===", flush=True)

    # Patch 3: keep </think> special token during detokenization when --reasoning-parser qwen4 is active
    serving_chat_py = os.path.join(
        REPO_DIR, "python", "sglang", "srt", "entrypoints", "openai", "serving_chat.py"
    )
    if os.path.isfile(serving_chat_py):
        with open(serving_chat_py, "r", encoding="utf-8") as fh:
            sc_content = fh.read()
        if 'if self.reasoning_parser == "qwen4":' not in sc_content:
            old_sc = '        if self.reasoning_parser == "xing4_0":\n            request.skip_special_tokens = False\n'
            new_sc = (
                '        if self.reasoning_parser == "xing4_0":\n'
                '            request.skip_special_tokens = False\n'
                '        if self.reasoning_parser == "qwen4":\n'
                '            request.skip_special_tokens = False\n'
            )
            if old_sc in sc_content:
                tmp_sc = serving_chat_py + ".tmp"
                with open(tmp_sc, "w", encoding="utf-8", newline="\n") as fh:
                    fh.write(sc_content.replace(old_sc, new_sc, 1))
                os.replace(tmp_sc, serving_chat_py)
                print("=== Applied idempotent qwen4 skip_special_tokens patch to serving_chat.py ===", flush=True)


def ensure_sglang_venv() -> str:
    py_bin = os.path.join(VENV_DIR, "bin", "python")
    ok, detail = verify_sglang_cli(py_bin)
    if ok:
        ensure_sglang_qwen4_compat_patch()
        print(f"=== Reusing verified SGLang venv at {VENV_DIR} ===", flush=True)
        return py_bin

    print(f"=== Installing SGLang main into {VENV_DIR} ({detail}) ===", flush=True)
    os.makedirs(WORK_DIR, exist_ok=True)
    if not os.path.isdir(os.path.join(REPO_DIR, ".git")):
        run(f"git clone --depth 1 --branch main https://github.com/sgl-project/sglang.git {shlex.quote(REPO_DIR)}")

    base_py = "/usr/bin/python3.12" if os.path.isfile("/usr/bin/python3.12") else (shutil.which("python3") or sys.executable)
    uv_bin = shutil.which("uv")
    if not uv_bin:
        run("pip install -q -U uv")
        uv_bin = shutil.which("uv") or "uv"

    if not os.path.isfile(py_bin):
        run(f"{shlex.quote(uv_bin)} venv --python {shlex.quote(base_py)} {shlex.quote(VENV_DIR)}")

    env = os.environ.copy()
    env["UV_NO_CACHE"] = "1"
    env["SGLANG_BUILD_RUST_EXTS"] = "none"

    run(
        f"{shlex.quote(uv_bin)} pip install --python {shlex.quote(py_bin)} --no-cache "
        '"setuptools>=61.0" "setuptools-scm>=8.0" wheel',
        env=env,
    )
    run(
        f"{shlex.quote(uv_bin)} pip install --python {shlex.quote(py_bin)} --no-cache "
        '--index-url https://download.pytorch.org/whl/cu130 "torch==2.14.1" "torchaudio==2.11.0" "torchvision"',
        env=env,
    )
    run(
        f"{shlex.quote(uv_bin)} pip install --python {shlex.quote(py_bin)} --no-cache --no-build-isolation "
        "--extra-index-url https://download.pytorch.org/whl/cu130 --index-strategy unsafe-best-match "
        f"-e {shlex.quote(os.path.join(REPO_DIR, 'python'))}",
        env=env,
    )

    ok2, detail2 = verify_sglang_cli(py_bin)
    if not ok2:
        raise RuntimeError(f"SGLang main verification failed after installation: {detail2}")
    ensure_sglang_qwen4_compat_patch()
    print("=== SGLang main CLI verification passed ===", flush=True)
    return py_bin


def _check_model_complete() -> tuple[bool, int, list[str]]:
    idx_path = os.path.join(MODEL_DIR, "model.safetensors.index.json")
    cfg_path = os.path.join(MODEL_DIR, "config.json")
    if not (os.path.isfile(idx_path) and os.path.isfile(cfg_path)):
        return False, 0, []
    try:
        with open(idx_path, "r", encoding="utf-8") as fh:
            idx = json.load(fh)
        shards = sorted(set(idx.get("weight_map", {}).values()))
    except (OSError, ValueError):
        return False, 0, []
    if not shards:
        return False, 0, []
    for shard in shards:
        full = os.path.join(MODEL_DIR, shard)
        if not os.path.isfile(full) or os.path.getsize(full) == 0:
            return False, len(shards), []
    dflash_weights = []
    if os.path.isdir(DFLASH_DIR) and os.path.isfile(os.path.join(DFLASH_DIR, "config.json")):
        dflash_weights = sorted(
            f for f in os.listdir(DFLASH_DIR)
            if f.endswith(".safetensors") and os.path.getsize(os.path.join(DFLASH_DIR, f)) > 0
        )
    return True, len(shards), dflash_weights


def ensure_modelopt_quant_file(model_dir: str):
    """Materialize hf_quant_config.json from config.json when SGLang expects it for modelopt_mixed."""
    hf_q_path = os.path.join(model_dir, "hf_quant_config.json")
    if os.path.isfile(hf_q_path):
        return
    cfg_path = os.path.join(model_dir, "config.json")
    if not os.path.isfile(cfg_path):
        return
    try:
        with open(cfg_path, "r", encoding="utf-8") as fh:
            cfg = json.load(fh)
    except (OSError, ValueError):
        return
    qc = cfg.get("quantization_config")
    if not isinstance(qc, dict):
        return
    if qc.get("quant_algo") == "MIXED_PRECISION" and qc.get("quantized_layers"):
        payload = {
            "producer": qc.get("producer") or {"name": "modelopt", "version": "0.0"},
            "quantization": {
                "quant_algo": qc["quant_algo"],
                "kv_cache_quant_algo": qc.get("kv_cache_quant_algo"),
                "exclude_modules": qc.get("exclude_modules", qc.get("ignore", [])),
                "quantized_layers": qc["quantized_layers"],
            },
        }
        tmp_path = hf_q_path + ".tmp"
        with open(tmp_path, "w", encoding="utf-8", newline="\n") as fh:
            json.dump(payload, fh, indent=2)
            fh.write("\n")
        os.replace(tmp_path, hf_q_path)
        print(f"=== Materialized {hf_q_path} from config.json (modelopt_mixed) ===", flush=True)


def ensure_model_weights() -> tuple[str, Optional[str]]:
    os.makedirs(MODEL_DIR, exist_ok=True)
    os.environ["HF_XET_HIGH_PERFORMANCE"] = "1"

    repo_marker = os.path.join(MODEL_DIR, ".primary_repo")
    prev_repo = ""
    if os.path.isfile(repo_marker):
        try:
            with open(repo_marker, "r", encoding="utf-8") as fh:
                prev_repo = fh.read().strip()
        except OSError:
            prev_repo = ""
    if prev_repo and prev_repo != PRIMARY_REPO:
        print(f"=== Switching model repo ({prev_repo} -> {PRIMARY_REPO}); cleaning {MODEL_DIR} ===", flush=True)
        shutil.rmtree(MODEL_DIR, ignore_errors=True)
        os.makedirs(MODEL_DIR, exist_ok=True)

    complete, shard_count, dflash_weights = _check_model_complete()
    if complete and dflash_weights:
        print(
            f"=== Reusing verified weights ({PRIMARY_REPO}, {shard_count} shards, dflash2={dflash_weights}) ===",
            flush=True,
        )
        ensure_modelopt_quant_file(MODEL_DIR)
        return MODEL_DIR, DFLASH_DIR

    from huggingface_hub import snapshot_download

    if not complete and gdrive_enabled() and PRIMARY_REPO == "Blackfrost-AI/Cyber-Frost-35B-NVFP4":
        gd_files = gdrive_list_names("04-sglang-cyberfrost-nvfp4-source")
        if "config.json" in gd_files:
            if gdrive_copy("04-sglang-cyberfrost-nvfp4-source", MODEL_DIR, is_file=False):
                complete, shard_count, dflash_weights = _check_model_complete()
                if complete:
                    with open(repo_marker, "w", encoding="utf-8") as fh:
                        fh.write(PRIMARY_REPO + "\n")
                    print(
                        f"=== [GDrive] Main weights verified ({PRIMARY_REPO}, {shard_count} shards, dflash2={dflash_weights}) ===",
                        flush=True,
                    )
                else:
                    print("[warn] [GDrive] Pulled 04-sglang-cyberfrost-nvfp4-source incomplete; falling back to HuggingFace.", flush=True)

    if not complete:
        t0 = time.time()
        print(f"=== Downloading {PRIMARY_REPO} -> {MODEL_DIR} (HF_XET_HIGH_PERFORMANCE=1) ===", flush=True)
        snapshot_download(repo_id=PRIMARY_REPO, local_dir=MODEL_DIR)
        complete, shard_count, dflash_weights = _check_model_complete()
        if not complete:
            raise RuntimeError(f"Model download incomplete under {MODEL_DIR}")
        with open(repo_marker, "w", encoding="utf-8") as fh:
            fh.write(PRIMARY_REPO + "\n")
        print(f"=== Main weights verified ({PRIMARY_REPO}, {shard_count} shards, {time.time() - t0:.1f}s) ===", flush=True)

    if not dflash_weights:
        print(f"=== dflash2/ incomplete; downloading {DFLASH_REPO} -> {DFLASH_DIR} ===", flush=True)
        os.makedirs(DFLASH_DIR, exist_ok=True)
        snapshot_download(repo_id=DFLASH_REPO, local_dir=DFLASH_DIR)
        _, _, dflash_weights = _check_model_complete()
        if not dflash_weights:
            raise RuntimeError(f"DFlash2 weights missing in {DFLASH_DIR} after fallback download")
        print(f"=== Verified fallback dflash2 weights: {dflash_weights} ===", flush=True)

    ensure_modelopt_quant_file(MODEL_DIR)
    return MODEL_DIR, DFLASH_DIR


def check_old_llama_idle():
    """Refuse to kill an active llama.cpp request unless FORCE_STOP_BUSY=1."""
    url = f"http://127.0.0.1:{REMOTE_PORT}/slots"
    try:
        with urllib.request.urlopen(url, timeout=3) as resp:
            if resp.status != 200:
                return
            payload = json.loads(resp.read().decode("utf-8", errors="replace"))
    except Exception:
        return

    if not isinstance(payload, list):
        return

    busy = [s for s in payload if isinstance(s, dict) and s.get("is_processing") is True]
    if busy:
        summary = ", ".join(
            f"slot={s.get('id')} task={s.get('id_task')} prompt={s.get('n_prompt_tokens')}"
            for s in busy
        )
        if FORCE_STOP_BUSY:
            print(f"[warn] FORCE_STOP_BUSY=1: overriding busy llama slots ({summary})", flush=True)
        else:
            raise RuntimeError(
                f"Active llama.cpp request detected on {url} ({summary}). "
                "Refusing to interrupt active user task; retry when idle or set FORCE_STOP_BUSY=1."
            )


def _to_pgrep_pattern(pattern: str, exact: bool) -> str:
    if exact or not pattern:
        return pattern
    # Bracket first char so pgrep/pkill never matches itself when scanning /proc/*/cmdline
    return f"[{pattern[0]}]{pattern[1:]}"


def _pgrep_alive(pattern: str, exact: bool = True) -> bool:
    flag = "-x" if exact else "-f"
    pat = _to_pgrep_pattern(pattern, exact)
    chk = subprocess.run(["pgrep", flag, pat], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return chk.returncode == 0


def stop_service_smoothly(label: str, tmux_names: Sequence[str], proc_pattern: str, exact_proc: bool = True):
    for name in tmux_names:
        subprocess.run(
            ["tmux", "kill-session", "-t", f"={name}"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )

    if not _pgrep_alive(proc_pattern, exact=exact_proc):
        print(f"[stop] {label}: no running process found.", flush=True)
        return

    flag = "-x" if exact_proc else "-f"
    pat = _to_pgrep_pattern(proc_pattern, exact_proc)
    print(f"[stop] Sending SIGTERM to {label} ({proc_pattern})...", flush=True)
    subprocess.run(["pkill", "-TERM", flag, pat], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
    for sec in range(60):
        if not _pgrep_alive(proc_pattern, exact=exact_proc):
            print(f"[stop] {label} exited cleanly after {sec}s.", flush=True)
            return
        if sec % 5 == 0:
            print(f"[stop] waiting {label} teardown ({sec}s)...", flush=True)
        time.sleep(1.0)

    print(f"[stop] Sending SIGKILL to {label} ({proc_pattern})...", flush=True)
    subprocess.run(["pkill", "-KILL", flag, pat], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
    for sec in range(30):
        if not _pgrep_alive(proc_pattern, exact=exact_proc):
            print(f"[stop] {label} reclaimed after SIGKILL ({sec}s).", flush=True)
            return
        if sec % 5 == 0:
            print(f"[stop] waiting {label} kernel reclaim ({sec}s)...", flush=True)
        time.sleep(1.0)
    print(f"[warn] {label} still present after teardown wait; proceeding carefully.", flush=True)


def teardown_conflicting_services():
    # Always stop previous cyberfrost SGLang server
    stop_service_smoothly("sglang/cyberfrost", (TMUX_SESSION,), "sglang.launch_server", exact_proc=False)
    # Stop llama (port 18081) while keeping /content/llama-work intact
    stop_service_smoothly("llama-server", ("deploy", "llama"), "llama-server", exact_proc=True)
    if DEPLOY_MODE == "single":
        # Single-model mode frees full 96GB G4 VRAM while preserving /content/infernix-work on disk
        stop_service_smoothly(
            "infernix-serve",
            ("deploy-modeb", "infernix-deploy", "infernix"),
            "infernix-serve",
            exact_proc=True,
        )
    else:
        print("[mode=coexist] Preserving running infernix tmux (18080).", flush=True)

    # Brief settle for GPU VRAM release
    time.sleep(2.0)


def build_sglang_command(
    py_bin: str,
    model_dir: str,
    dflash_dir: Optional[str],
    mem_fraction: float,
    kv_cache_dtype: str,
    context_length: int,
    enable_dflash: bool,
) -> str:
    args = [
        py_bin,
        "-m", "sglang.launch_server",
        "--model-path", model_dir,
        "--served-model-name", MODEL_ALIAS,
        "--trust-remote-code",
        "--tp-size", "1",
        "--mem-fraction-static", f"{mem_fraction:.2f}",
        "--kv-cache-dtype", kv_cache_dtype,
        "--context-length", str(context_length),
        "--reasoning-parser", "qwen4",
        "--tool-call-parser", "qwen4",
        "--enable-metrics",
        "--host", "127.0.0.1",
        "--port", str(REMOTE_PORT),
    ]
    if SGLANG_PLE_OFFLOAD:
        args.append("--ple-offload-embedding")
    if enable_dflash and dflash_dir:
        args += [
            "--speculative-algorithm", "DFLASH",
            "--speculative-draft-model-path", dflash_dir,
            "--speculative-draft-kv-cache-dtype", SGLANG_DRAFT_KV_DTYPE,
            "--speculative-dflash-block-size", str(SGLANG_DFLASH_BLOCK_SIZE),
        ]
    return " ".join(shlex.quote(a) for a in args)


def launch_in_tmux(server_cmd: str, extra_exports: Optional[dict] = None):
    stop_service_smoothly("sglang/cyberfrost", (TMUX_SESSION,), "sglang.launch_server", exact_proc=False)
    rotate_log(LOG_FILE, LOG_MAX_BYTES)
    launcher = os.path.join(WORK_DIR, "run_cyberfrost.sh")
    with open(launcher, "w", encoding="utf-8", newline="\n") as fh:
        fh.write("#!/usr/bin/env bash\n")
        fh.write("set -o pipefail\n")
        fh.write("export PYTHONUNBUFFERED=1\n")
        fh.write(f"export PATH={shlex.quote(os.path.join(VENV_DIR, 'bin'))}:\"$PATH\"\n")
        if extra_exports:
            for k, v in extra_exports.items():
                fh.write(f"export {k}={shlex.quote(str(v))}\n")
        fh.write(
            f"printf '=== [%s] starting cyberfrost server (mode={DEPLOY_MODE}) ===\\n' \"$(date -Is)\" >> {shlex.quote(LOG_FILE)}\n"
        )
        fh.write(f"{server_cmd} 2>&1 | tee -a {shlex.quote(LOG_FILE)}\n")
    os.chmod(launcher, 0o755)
    run(f"tmux new-session -d -s {shlex.quote(TMUX_SESSION)} {shlex.quote(launcher)}")


def wait_for_ready(timeout_sec: int = READY_TIMEOUT_SEC) -> tuple[bool, str]:
    url = f"http://127.0.0.1:{REMOTE_PORT}/v1/models"
    start = time.time()
    deadline = start + timeout_sec
    last_err = "no response yet"
    last_beat = 0.0
    while time.time() < deadline:
        chk = subprocess.run(f"tmux has-session -t ={shlex.quote(TMUX_SESSION)} 2>/dev/null", shell=True)
        if chk.returncode != 0:
            return False, f"tmux session ={TMUX_SESSION} exited prematurely"
        try:
            with urllib.request.urlopen(url, timeout=3) as resp:
                if resp.status == 200:
                    body = resp.read().decode("utf-8", errors="replace")
                    if MODEL_ALIAS in body:
                        return True, body
                    last_err = f"model alias {MODEL_ALIAS!r} missing from /v1/models"
        except (urllib.error.URLError, OSError, TimeoutError) as exc:
            last_err = str(exc)

        elapsed = time.time() - start
        if elapsed - last_beat >= 15.0:
            last_beat = elapsed
            print(f"[wait] waiting for {url} ({int(elapsed)}s/{timeout_sec}s; last={last_err})", flush=True)
        time.sleep(3.0)
    return False, f"Timed out after {timeout_sec}s waiting for {url} (last error: {last_err})"


def launch_infernix_fallback(model_dir: str) -> tuple[bool, str]:
    repo_root = os.path.join(INFERNIX_WORK_DIR, "Infernix")
    if not (os.path.isfile(INFERNIX_CONVERTER) and os.path.isfile(INFERNIX_BIN)):
        return False, f"Infernix fallback binaries/converter missing ({INFERNIX_CONVERTER}, {INFERNIX_BIN})"

    os.makedirs(INFERNIX_OUT_DIR, exist_ok=True)
    inf_out = os.path.join(INFERNIX_OUT_DIR, f"{MODEL_ALIAS}.infernix")
    ngram_out = os.path.join(INFERNIX_OUT_DIR, f"{MODEL_ALIAS}.ngram")
    inf_files = sorted(glob.glob(os.path.join(INFERNIX_OUT_DIR, "*.infernix")))
    ngram_files = sorted(glob.glob(os.path.join(INFERNIX_OUT_DIR, "*.ngram")))

    if not (inf_files and ngram_files):
        print("=== [Fallback] Converting Cyber-Frost-35B-NVFP4 via Infernix tools.convert (qwen4_exp) ===", flush=True)
        conv_args = [
            "python3", "-m", "tools.convert",
            "--model", model_dir,
            "--recipe", "qwen4_35b_a3b_nvfp4_dense8",
            "--components", "text,vision,mtp,dflash2",
            "--source", f"dflash2={DFLASH_DIR}",
            "--proposal",
            "--screen-heads",
            "--name", MODEL_ALIAS,
            "--out", inf_out,
            "--ngram-out", ngram_out,
        ]
        conv_env = os.environ.copy()
        conv_env["PYTHONPATH"] = f"{repo_root}:{conv_env.get('PYTHONPATH', '')}".rstrip(":")
        res = run(" ".join(shlex.quote(a) for a in conv_args), check=False, env=conv_env)
        if res.returncode != 0:
            return False, f"tools.convert (qwen4_exp) failed (rc={res.returncode})"
        inf_files = sorted(glob.glob(os.path.join(INFERNIX_OUT_DIR, "*.infernix")))
        ngram_files = sorted(glob.glob(os.path.join(INFERNIX_OUT_DIR, "*.ngram")))
        if not (inf_files and ngram_files):
            return False, f"No .infernix/.ngram generated in {INFERNIX_OUT_DIR}"

    cmd_args = [
        INFERNIX_BIN,
        inf_files[0],
        "--ngram-volume", ngram_files[0],
        "--ngram-residency", "ram",
        "--max-context", "auto",
        "--kv-dtype", "int8",
        "--spec", "dflash2",
        "--draft-tokens", "auto",
        "--lm-head-draft",
        "--vision",
        "--vision-offload", "off",
        "--host-context-mib", "65536",
        "--ram-free-mib", "65536",
        "--model-id", MODEL_ALIAS,
        "--any-model-name",
        "--host", "127.0.0.1",
        "--port", str(REMOTE_PORT),
    ]
    cmd_str = " ".join(shlex.quote(a) for a in cmd_args)
    print("=== [Fallback] Launching infernix-serve for Cyber-Frost-35B ===", flush=True)
    print(cmd_str, flush=True)
    ld_path = (
        f"{INFERNIX_LIB}:/usr/local/cuda-13.4/compat:"
        f"/usr/local/cuda-13.4/targets/x86_64-linux/lib:/opt/pdfium/lib:{os.environ.get('LD_LIBRARY_PATH', '')}"
    ).rstrip(":")
    launch_in_tmux(cmd_str, extra_exports={"LD_LIBRARY_PATH": ld_path})
    return wait_for_ready(timeout_sec=240)


def restore_flashinfer_cache():
    cache_tar = os.path.join(WORK_DIR, "flashinfer-sm120a-cache.tar.gz")
    cache_root = "/root/.cache/sglang/.cache/flashinfer"
    existing_so = glob.glob(os.path.join(cache_root, "*", "120f", "cached_ops", "topk", "topk.so"))
    if not existing_so and not os.path.isfile(cache_tar) and gdrive_enabled():
        if "flashinfer-sm120a-cache.tar.gz" in gdrive_list_names("02-binaries-and-caches"):
            gdrive_copy("02-binaries-and-caches/flashinfer-sm120a-cache.tar.gz", cache_tar, is_file=True)
    if not os.path.isfile(cache_tar):
        return
    try:
        os.makedirs(cache_root, exist_ok=True)
        existing_so = glob.glob(os.path.join(cache_root, "*", "120f", "cached_ops", "topk", "topk.so"))
        if not existing_so:
            print(f"=== [FLASHINFER_CACHE] Extracting {cache_tar} -> {cache_root} ===", flush=True)
            res = run(f"tar -xzf {shlex.quote(cache_tar)} -C {shlex.quote(cache_root)}", check=False)
            if res.returncode != 0:
                print(f"[warn] FlashInfer cache extract failed (rc={res.returncode}), will compile normally.", flush=True)
                return
        # Ensure .so mtimes are newer than freshly installed .cu sources so ninja skips recompilation
        run(f"find {shlex.quote(cache_root)} -name '*.so' -exec touch {{}} + 2>/dev/null || true", check=False)
        so_list = glob.glob(os.path.join(cache_root, "*", "120f", "cached_ops", "*", "*.so"))
        print(f"[FLASHINFER_CACHE] Ready with {len(so_list)} precompiled sm_120a kernel .so files", flush=True)
    except Exception as exc:
        print(f"[warn] FlashInfer cache restore skipped: {exc}", flush=True)


def save_flashinfer_cache_snapshot():
    cache_tar = os.path.join(WORK_DIR, "flashinfer-sm120a-cache.tar.gz")
    cache_root = "/root/.cache/sglang/.cache/flashinfer"
    if os.path.isfile(cache_tar) or not os.path.isdir(cache_root):
        return
    try:
        ops_dirs = glob.glob(os.path.join(cache_root, "*", "120f", "cached_ops"))
        if not ops_dirs:
            return
        rel_dirs = " ".join(shlex.quote(os.path.relpath(d, cache_root)) for d in ops_dirs)
        tmp_tar = cache_tar + ".tmp"
        cmd = f"cd {shlex.quote(cache_root)} && tar --exclude='*/tmp' --exclude='*.o' --exclude='*.d' -czf {shlex.quote(tmp_tar)} {rel_dirs}"
        res = run(cmd, check=False)
        if res.returncode == 0 and os.path.isfile(tmp_tar):
            os.replace(tmp_tar, cache_tar)
            print(f"[FLASHINFER_CACHE] Saved snapshot -> {cache_tar}", flush=True)
    except Exception:
        pass


def main():
    os.makedirs(WORK_DIR, exist_ok=True)
    run("command -v tmux >/dev/null 2>&1 || (apt-get update -qq && apt-get install -y -qq tmux)")
    run("command -v ninja >/dev/null 2>&1 || (apt-get update -qq && apt-get install -y -qq ninja-build)")

    gpu_name, cc, vram_used, vram_total = detect_gpu()
    ram_total, ram_avail = detect_ram_gib()
    print(
        f"=== GPU: {gpu_name} (sm_{cc.replace('.', '')}, {vram_used}/{vram_total} MiB) | "
        f"RAM: {ram_avail:.1f}/{ram_total:.1f} GiB avail | Mode: {DEPLOY_MODE} ===",
        flush=True,
    )
    run("df -h /content", check=False)

    # Hopper (sm_90 / H100) lacks native FP4 tensor cores: auto-select FP8 repo if NVFP4 was requested
    global PRIMARY_REPO
    if cc.startswith("9.") and "NVFP4" in PRIMARY_REPO.upper():
        PRIMARY_REPO = "Blackfrost-AI/Cyber-Frost-35B-FP8"
        print(f"=== Auto-switched PRIMARY_REPO -> {PRIMARY_REPO} for Hopper sm_{cc.replace('.', '')} ===", flush=True)

    # Phase 1: non-disruptive env & weight preparation before stopping old services
    try:
        py_bin = ensure_sglang_venv()
        restore_flashinfer_cache()
        model_dir, dflash_dir = ensure_model_weights()
    finally:
        if GDRIVE_RCLONE_CONF and GDRIVE_RCLONE_CONF.startswith("/tmp/") and os.path.isfile(GDRIVE_RCLONE_CONF):
            try:
                os.remove(GDRIVE_RCLONE_CONF)
            except OSError:
                pass

    # Phase 2: idle guard + smooth teardown
    check_old_llama_idle()
    teardown_conflicting_services()

    mem_fraction = SGLANG_MEM_FRACTION
    if mem_fraction is None:
        mem_fraction = 0.82 if DEPLOY_MODE == "single" else 0.55

    context_length = SGLANG_CONTEXT_LENGTH
    if context_length is None:
        if vram_total < 85000:
            context_length = 262144
        else:
            context_length = 1048576 if DEPLOY_MODE == "single" else 262144

    # Try primary KV cache dtype first, then bf16, and finally without DFLASH if speculative draft fails
    launch_plans = [(SGLANG_KV_CACHE_DTYPE, SGLANG_ENABLE_DFLASH)]
    if SGLANG_KV_CACHE_DTYPE == "fp8_e4m3":
        launch_plans.append(("bf16", SGLANG_ENABLE_DFLASH))
    if SGLANG_ENABLE_DFLASH:
        launch_plans.append((SGLANG_KV_CACHE_DTYPE, False))
        if SGLANG_KV_CACHE_DTYPE == "fp8_e4m3":
            launch_plans.append(("bf16", False))

    launched_engine = None
    launched_kv_dtype = None
    ready_body = ""
    last_failure = ""

    for idx, (kv_dtype, use_dflash) in enumerate(launch_plans):
        cmd_str = build_sglang_command(
            py_bin=py_bin,
            model_dir=model_dir,
            dflash_dir=dflash_dir,
            mem_fraction=mem_fraction,
            kv_cache_dtype=kv_dtype,
            context_length=context_length,
            enable_dflash=use_dflash,
        )
        print(
            f"=== Starting SGLang attempt {idx + 1}/{len(launch_plans)} "
            f"(repo={PRIMARY_REPO}, kv_cache_dtype={kv_dtype}, mem_fraction={mem_fraction:.2f}, ctx={context_length}, dflash={use_dflash}) ===",
            flush=True,
        )
        print(cmd_str, flush=True)
        launch_in_tmux(cmd_str)
        ok, detail = wait_for_ready(timeout_sec=READY_TIMEOUT_SEC)
        if ok:
            launched_engine = "sglang"
            launched_kv_dtype = kv_dtype
            ready_body = detail
            break
        last_failure = detail
        print(f"[warn] SGLang attempt (kv_cache_dtype={kv_dtype}, dflash={use_dflash}) failed: {detail}", flush=True)
        run(f"tail -n 50 {shlex.quote(LOG_FILE)} || true", check=False)

    if not launched_engine and ALLOW_INFERNIX_FALLBACK:
        ok, detail = launch_infernix_fallback(model_dir)
        if ok:
            launched_engine = "infernix"
            launched_kv_dtype = "infernix-native"
            ready_body = detail
        else:
            last_failure = f"sglang failed ({last_failure}); infernix fallback failed ({detail})"

    if not launched_engine:
        raise RuntimeError(f"Cyber-Frost-35B deployment failed: {last_failure}")

    if launched_engine == "sglang":
        save_flashinfer_cache_snapshot()

    print("=== READY: /v1/models ===", flush=True)
    print(ready_body, flush=True)
    run("nvidia-smi --query-gpu=name,memory.used,memory.total,utilization.gpu --format=csv", check=False)
    run("free -h", check=False)
    run("df -h /content", check=False)
    run("ss -tlnp 2>/dev/null | grep -E '18080|18081' || true", check=False)
    print(
        f"DEPLOY_OK engine={launched_engine} mode={DEPLOY_MODE} repo={PRIMARY_REPO} "
        f"kv_cache_dtype={launched_kv_dtype} ctx={context_length} "
        f"remote_port={REMOTE_PORT} alias={MODEL_ALIAS}",
        flush=True,
    )


if __name__ == "__main__":
    main()
