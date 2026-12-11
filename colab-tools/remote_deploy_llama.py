#!/usr/bin/env python3
"""Colab VM remote deployer for llama.cpp + Cyber-Frost-35B (Mode A).

Designed to run via: colab exec -s <session> -f remote_deploy_llama.py --timeout 0
Automatically adapts quantization, context window, concurrency, PLE offload, and
DFlash2 speculative decoding to the detected GPU VRAM. Binds strictly to
127.0.0.1:18081 so it never collides with Colab's built-in node server on *:8080.
"""

import glob
import json
import os
import shlex
import shutil
import subprocess
import sys
import time
from typing import Optional
import urllib.error
import urllib.request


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
    raw = os.environ.get(name, "").strip()
    if not raw:
        return None
    try:
        value = int(raw)
    except ValueError as exc:
        raise ValueError(f"Environment variable {name} must be an integer when set, got {raw!r}") from exc
    if value < min_value:
        raise ValueError(f"Environment variable {name} must be >= {min_value}, got {value}")
    return value


REASONING_EFFORT = os.environ.get("REASONING_EFFORT", "high")
ENABLE_VISION = os.environ.get("ENABLE_VISION", "0").lower() in ("1", "true", "yes")
REMOTE_PORT = _parse_int_env("REMOTE_PORT", "18081", min_value=1)
MODEL_ALIAS = os.environ.get("MODEL_ALIAS", "Cyber-Frost-35B")
PRIMARY_REPO = os.environ.get("REPO_ID", "freakyskittle/Cyber-Frost-35B-GGUF")
FALLBACK_REPO = "Abiray/Qwen4-35B-A3B-Uncensored-abliterated-i1-GGUF"

LLAMA_TIMEOUT = _parse_int_env("LLAMA_TIMEOUT", "3600", min_value=1)
LLAMA_SSE_PING_INTERVAL = _parse_int_env("LLAMA_SSE_PING_INTERVAL", "15", min_value=-1)
LLAMA_CACHE_RAM_MIB = _parse_int_env("LLAMA_CACHE_RAM_MIB", "8192", min_value=-1)
LLAMA_CTX_TOTAL = _parse_optional_int_env("LLAMA_CTX_TOTAL", min_value=1)
LLAMA_N_PARALLEL = _parse_optional_int_env("LLAMA_N_PARALLEL", min_value=1)
LLAMA_ALLOW_FALLBACK = os.environ.get("LLAMA_ALLOW_FALLBACK", "0").strip() == "1"

WORK_DIR = "/content/llama-work"
BIN_DIR = os.path.join(WORK_DIR, "bin")
MODEL_DIR = os.path.join(WORK_DIR, "models")
LOG_FILE = os.path.join(WORK_DIR, "server.log")
LOG_MAX_BYTES = 5 * 1024 * 1024


def run(cmd: str, check: bool = True, capture: bool = False):
    print(f"$ {cmd}", flush=True)
    return subprocess.run(
        cmd,
        shell=True,
        check=check,
        text=True,
        capture_output=capture,
    )


def detect_gpu():
    try:
        out = subprocess.check_output(
            "nvidia-smi --query-gpu=name,memory.total --format=csv,noheader,nounits",
            shell=True,
            text=True,
        ).strip()
    except subprocess.CalledProcessError as exc:
        raise RuntimeError(
            "No NVIDIA GPU detected (nvidia-smi failed). Make sure the Colab session was allocated with --gpu."
        ) from exc
    line = out.splitlines()[0]
    name, vram_str = [x.strip() for x in line.split(",", 1)]
    return name, int(vram_str)


def detect_ram_gib():
    try:
        with open("/proc/meminfo", "r", encoding="utf-8") as fh:
            for line in fh:
                if line.startswith("MemTotal:"):
                    kb = int(line.split()[1])
                    return kb / (1024.0 * 1024.0)
    except (OSError, ValueError) as exc:
        print(f"[warn] Failed to read /proc/meminfo ({exc}); defaulting RAM estimate to 16.0 GiB", flush=True)
    return 16.0


def choose_profile(vram_mib: int, ram_gib: float = 50.0):
    """Select exact verified Cyber-Frost-35B-GGUF quant & runtime settings by VRAM & RAM."""
    if vram_mib >= 85000:
        # G4 96GB Blackwell: full Q8_0 in VRAM + DFlash2 Q8_0 + 2 slots x 256K
        return {
            "tier": "G4-96GB",
            "patterns": ["Q8_0/*.gguf", "DFlash2/Cyber-Frost-35B-DFlash2-Q8_0.gguf"],
            "model_glob": "Q8_0/*-00001-of-*.gguf",
            "draft_rel": "DFlash2/Cyber-Frost-35B-DFlash2-Q8_0.gguf",
            "ctx_total": 524288,
            "n_parallel": 2,
            "extra_ot": None,
            "safe_ot": None,
            "fallback_file": "Qwen4-35B-A3B-Uncensored-i1-Q6_K.gguf",
        }
    if vram_mib >= 70000:
        # H100 / A100 80GB: full Q8_0 in VRAM + DFlash2 Q8_0 + 256K
        return {
            "tier": "80GB-Class",
            "patterns": ["Q8_0/*.gguf", "DFlash2/Cyber-Frost-35B-DFlash2-Q8_0.gguf"],
            "model_glob": "Q8_0/*-00001-of-*.gguf",
            "draft_rel": "DFlash2/Cyber-Frost-35B-DFlash2-Q8_0.gguf",
            "ctx_total": 262144,
            "n_parallel": 1,
            "extra_ot": None,
            "safe_ot": None,
            "fallback_file": "Qwen4-35B-A3B-Uncensored-i1-Q6_K.gguf",
        }
    if vram_mib >= 38000:
        # A100 40GB: Q5_K_M (41GB) with PLE lookup table in System RAM (~28GB VRAM)
        return {
            "tier": "40GB-Class",
            "patterns": ["Q5_K_M/*.gguf", "DFlash2/Cyber-Frost-35B-DFlash2-Q4_K_M.gguf"],
            "model_glob": "Q5_K_M/*.gguf",
            "draft_rel": "DFlash2/Cyber-Frost-35B-DFlash2-Q4_K_M.gguf",
            "ctx_total": 131072,
            "n_parallel": 1,
            "extra_ot": "per_layer_token_embd=CPU",
            "safe_ot": "per_layer_token_embd=CPU",
            "fallback_file": "Qwen4-35B-A3B-Uncensored-i1-Q4_K_M.gguf",
        }
    if vram_mib >= 20000:
        # L4 24GB: IQ4_XS (31GB) with PLE in RAM (~20GB VRAM)
        return {
            "tier": "24GB-Class",
            "patterns": ["IQ4_XS/*.gguf", "DFlash2/Cyber-Frost-35B-DFlash2-Q4_K_M.gguf"],
            "model_glob": "IQ4_XS/*.gguf",
            "draft_rel": "DFlash2/Cyber-Frost-35B-DFlash2-Q4_K_M.gguf",
            "ctx_total": 65536,
            "n_parallel": 1,
            "extra_ot": "per_layer_token_embd=CPU",
            "safe_ot": "per_layer_token_embd=CPU",
            "fallback_file": "Qwen4-35B-A3B-Uncensored-i1-IQ4_XS.gguf",
        }
    if ram_gib >= 35.0:
        # T4 16GB High-RAM (51GB RAM): IQ4_XS with PLE + experts on CPU
        return {
            "tier": "16GB-HighRAM",
            "patterns": ["IQ4_XS/*.gguf"],
            "model_glob": "IQ4_XS/*.gguf",
            "draft_rel": None,
            "ctx_total": 32768,
            "n_parallel": 1,
            "extra_ot": "per_layer_token_embd=CPU,exps=CPU",
            "safe_ot": "per_layer_token_embd=CPU,exps=CPU",
            "fallback_file": "Qwen4-35B-A3B-Uncensored-i1-IQ4_XS.gguf",
        }
    # T4 16GB Standard (12GB RAM): IQ2_M (22.2 GiB total; ~11.5 GiB PLE mmap'd on CPU, ~10.7 GiB active on GPU!)
    return {
        "tier": "16GB-StdRAM",
        "patterns": ["IQ2_M/*.gguf"],
        "model_glob": "IQ2_M/*.gguf",
        "draft_rel": None,
        "ctx_total": 16384,
        "n_parallel": 1,
        "extra_ot": "per_layer_token_embd=CPU",
        "safe_ot": "per_layer_token_embd=CPU,exps=CPU",
        "fallback_file": "Qwen4-35B-A3B-Uncensored-i1-IQ3_M.gguf",
    }


def ensure_llama_cpp():
    os.makedirs(BIN_DIR, exist_ok=True)
    server_bin = os.path.join(BIN_DIR, "llama-server")
    if not os.path.exists(server_bin):
        req = urllib.request.Request(
            "https://api.github.com/repos/ggml-org/llama.cpp/releases?per_page=10",
            headers={"User-Agent": "colab-llama-deployer"},
        )
        with urllib.request.urlopen(req, timeout=20) as resp:
            releases = json.loads(resp.read().decode("utf-8"))
        llama_url = None
        cudart_url = None
        chosen_tag = None
        for rel in releases:
            assets = rel.get("assets", [])
            l_match = next(
                (a["browser_download_url"] for a in assets if a["name"].startswith("llama-") and a["name"].endswith("-bin-ubuntu-cuda-12.8-x64.tar.gz")),
                None,
            )
            c_match = next(
                (a["browser_download_url"] for a in assets if a["name"].startswith("cudart-llama") and a["name"].endswith("-bin-ubuntu-cuda-12.8-x64.tar.gz")),
                None,
            )
            if l_match and c_match:
                chosen_tag = rel.get("tag_name")
                llama_url = l_match
                cudart_url = c_match
                break
        if not llama_url or not cudart_url:
            raise RuntimeError("Could not find Ubuntu CUDA 12.8 llama.cpp release assets on GitHub.")
        print(f"=== Downloading llama.cpp {chosen_tag} (CUDA 12.8) ===", flush=True)
        run(f"wget -q --show-progress -O {WORK_DIR}/llama.tar.gz {shlex.quote(llama_url)}")
        run(f"wget -q --show-progress -O {WORK_DIR}/cudart.tar.gz {shlex.quote(cudart_url)}")
        run(f"tar -xzf {WORK_DIR}/llama.tar.gz -C {BIN_DIR}")
        run(f"tar -xzf {WORK_DIR}/cudart.tar.gz -C {BIN_DIR}")
        # Flatten nested subdirectories from BOTH llama and cudart archives into BIN_DIR
        for root, _dirs, files in os.walk(BIN_DIR):
            if os.path.abspath(root) == os.path.abspath(BIN_DIR):
                continue
            for fname in files:
                src = os.path.join(root, fname)
                dst = os.path.join(BIN_DIR, fname)
                if not os.path.exists(dst):
                    shutil.move(src, dst)
        if not os.path.exists(server_bin):
            raise RuntimeError("llama-server binary not found after extracting release archive.")
        os.chmod(server_bin, 0o755)
    else:
        # Also ensure any nested cudart .so files from an earlier run are flattened
        for root, _dirs, files in os.walk(BIN_DIR):
            if os.path.abspath(root) == os.path.abspath(BIN_DIR):
                continue
            for fname in files:
                src = os.path.join(root, fname)
                dst = os.path.join(BIN_DIR, fname)
                if not os.path.exists(dst):
                    shutil.move(src, dst)

    ld_path = f"{BIN_DIR}:/usr/lib64-nvidia:{os.environ.get('LD_LIBRARY_PATH', '')}"
    dev = subprocess.check_output(
        f"LD_LIBRARY_PATH='{ld_path}' {server_bin} --list-devices",
        shell=True,
        text=True,
    )
    print("=== llama-server --list-devices ===\n" + dev.strip(), flush=True)
    if "CUDA" not in dev:
        raise RuntimeError("llama-server did not detect CUDA GPU! Refusing to fall back to CPU.")

    help_text = subprocess.check_output(
        f"LD_LIBRARY_PATH='{ld_path}' {server_bin} --help",
        shell=True,
        text=True,
        stderr=subprocess.STDOUT,
    )
    return server_bin, ld_path, help_text


def download_weights(profile):
    os.makedirs(MODEL_DIR, exist_ok=True)
    run("pip install -q -U huggingface_hub", check=False)
    os.environ["HF_XET_HIGH_PERFORMANCE"] = "1"
    from huggingface_hub import snapshot_download

    patterns = list(profile["patterns"])
    if ENABLE_VISION:
        patterns.append("mmproj-Cyber-Frost-35B-F16.gguf")

    try:
        print(f"=== Downloading {PRIMARY_REPO} ({patterns}) ===", flush=True)
        local_dir = snapshot_download(
            repo_id=PRIMARY_REPO,
            local_dir=MODEL_DIR,
            allow_patterns=patterns,
        )
        matches = sorted(glob.glob(os.path.join(local_dir, profile["model_glob"])))
        if not matches:
            raise FileNotFoundError(f"Pattern {profile['model_glob']} not found in {local_dir}")
        model_path = matches[0]
        draft_path = None
        if profile["draft_rel"]:
            cand = os.path.join(local_dir, profile["draft_rel"])
            if os.path.exists(cand):
                draft_path = cand
        mmproj_path = None
        if ENABLE_VISION:
            cand = os.path.join(local_dir, "mmproj-Cyber-Frost-35B-F16.gguf")
            if os.path.exists(cand):
                mmproj_path = cand
        return model_path, draft_path, mmproj_path, PRIMARY_REPO
    except Exception as exc:
        if not LLAMA_ALLOW_FALLBACK:
            raise RuntimeError(
                f"Primary repo {PRIMARY_REPO} download failed ({exc}). "
                f"Fallback to {FALLBACK_REPO} is disabled by default; set LLAMA_ALLOW_FALLBACK=1 to permit fallback."
            ) from exc
        print(
            f"[WARN] LLAMA_ALLOW_FALLBACK=1: Primary repo {PRIMARY_REPO} failed ({exc}); "
            f"falling back to {FALLBACK_REPO}",
            flush=True,
        )
        fb_dir = os.path.join(WORK_DIR, "models_fallback")
        fb_patterns = [profile["fallback_file"]]
        if ENABLE_VISION:
            fb_patterns.append("mmproj-Qwen4-35B-A3B-Uncensored-BF16.gguf")
        local_dir = snapshot_download(
            repo_id=FALLBACK_REPO,
            local_dir=fb_dir,
            allow_patterns=fb_patterns,
        )
        model_path = os.path.join(local_dir, profile["fallback_file"])
        mmproj_path = None
        if ENABLE_VISION:
            cand = os.path.join(local_dir, "mmproj-Qwen4-35B-A3B-Uncensored-BF16.gguf")
            if os.path.exists(cand):
                mmproj_path = cand
        return model_path, None, mmproj_path, FALLBACK_REPO


def rotate_log(log_path: str, max_bytes: int = LOG_MAX_BYTES):
    if os.path.exists(log_path) and os.path.getsize(log_path) >= max_bytes:
        os.replace(log_path, f"{log_path}.1")


def build_command(server_bin, model_path, draft_path, mmproj_path, profile, help_text, conservative=False):
    args = [
        server_bin,
        "-m", model_path,
        "--alias", MODEL_ALIAS,
        "--jinja",
        "-ngl", "99",
        "--flash-attn", "on",
        "--temp", "1.0",
        "--top-p", "0.95",
        "--top-k", "20",
        "--chat-template-kwargs", json.dumps({"reasoning_effort": REASONING_EFFORT}),
        "--metrics",
        "--timeout", str(LLAMA_TIMEOUT),
        "--sse-ping-interval", str(LLAMA_SSE_PING_INTERVAL),
        "-cram", str(LLAMA_CACHE_RAM_MIB),
        "--host", "127.0.0.1",
        "--port", str(REMOTE_PORT),
    ]
    ot = profile.get("safe_ot") if conservative else profile.get("extra_ot")
    if ot:
        args += ["-ot", ot]
    if mmproj_path:
        args += ["--mmproj", mmproj_path]

    base_ctx = LLAMA_CTX_TOTAL if LLAMA_CTX_TOTAL is not None else profile["ctx_total"]
    base_np = LLAMA_N_PARALLEL if LLAMA_N_PARALLEL is not None else profile["n_parallel"]

    if conservative:
        ctx = min(base_ctx, 8192 if profile["tier"].startswith("16GB") else 262144)
        args += ["-c", str(ctx), "-np", "1"]
        if "--spec-type" in help_text:
            args += ["--spec-type", "draft-mtp", "--spec-draft-n-max", "2"]
    else:
        args += ["-c", str(base_ctx), "-np", str(base_np)]
        args += ["-ctk", "q8_0", "-ctv", "q8_0"]
        if draft_path and "draft-dflash2" in help_text:
            args += [
                "-md", draft_path,
                "--spec-type", "draft-dflash2",
                "--spec-draft-n-max", "3",
                "-ngld", "99",
                "-ctkd", "f16",
                "-ctvd", "f16",
            ]
        elif "--spec-type" in help_text:
            args += ["--spec-type", "draft-mtp", "--spec-draft-n-max", "4"]

    return " ".join(shlex.quote(a) for a in args)


def launch_in_tmux(ld_path, server_cmd):
    run("tmux kill-session -t llama 2>/dev/null || true", check=False)
    run("pkill -x llama-server 2>/dev/null || true", check=False)
    time.sleep(1)

    rotate_log(LOG_FILE)
    launcher = os.path.join(WORK_DIR, "run_llama.sh")
    with open(launcher, "w", encoding="utf-8", newline="\n") as fh:
        fh.write("#!/usr/bin/env bash\n")
        fh.write("set -o pipefail\n")
        fh.write(f"export LD_LIBRARY_PATH={shlex.quote(ld_path)}\n")
        fh.write(
            f"printf '=== [%s] starting llama-server ===\\n' \"$(date -Is)\" >> {shlex.quote(LOG_FILE)}\n"
        )
        fh.write(f"{server_cmd} 2>&1 | tee -a {shlex.quote(LOG_FILE)}\n")
    os.chmod(launcher, 0o755)
    run(f"tmux new-session -d -s llama {shlex.quote(launcher)}")


def wait_for_ready(timeout_sec=240):
    url = f"http://127.0.0.1:{REMOTE_PORT}/v1/models"
    deadline = time.time() + timeout_sec
    last_err = "no response yet"
    while time.time() < deadline:
        # Check if tmux session died prematurely
        chk = subprocess.run("tmux has-session -t llama 2>/dev/null", shell=True)
        if chk.returncode != 0:
            return False, "tmux session exited prematurely"
        try:
            with urllib.request.urlopen(url, timeout=3) as resp:
                if resp.status == 200:
                    body = resp.read().decode("utf-8", errors="replace")
                    if MODEL_ALIAS in body:
                        return True, body
                    last_err = f"model alias {MODEL_ALIAS!r} missing from /v1/models response"
        except (urllib.error.URLError, OSError, TimeoutError) as exc:
            last_err = str(exc)
        time.sleep(3)
    return False, f"Timed out after {timeout_sec}s waiting for {url} (last error: {last_err})"


def main():
    os.makedirs(WORK_DIR, exist_ok=True)
    run("command -v tmux >/dev/null 2>&1 || (apt-get update -qq && apt-get install -y -qq tmux)")
    gpu_name, vram_mib = detect_gpu()
    ram_gib = detect_ram_gib()
    profile = choose_profile(vram_mib, ram_gib)
    print(f"=== GPU: {gpu_name} ({vram_mib} MiB) | RAM: {ram_gib:.1f} GiB | Tier: {profile['tier']} ===", flush=True)
    run("df -h /content", check=False)

    server_bin, ld_path, help_text = ensure_llama_cpp()
    model_path, draft_path, mmproj_path, used_repo = download_weights(profile)

    cmd_opt = build_command(server_bin, model_path, draft_path, mmproj_path, profile, help_text, conservative=False)
    print("=== Starting llama-server (optimized flags) ===", flush=True)
    print(cmd_opt, flush=True)
    launch_in_tmux(ld_path, cmd_opt)
    ok, detail = wait_for_ready(timeout_sec=240)

    if not ok:
        print(f"Optimized launch failed ({detail}). Last 40 log lines:", flush=True)
        run(f"tail -n 40 {shlex.quote(LOG_FILE)} || true", check=False)
        cmd_safe = build_command(server_bin, model_path, draft_path, mmproj_path, profile, help_text, conservative=True)
        print("=== Retrying llama-server (conservative fallback flags) ===", flush=True)
        print(cmd_safe, flush=True)
        launch_in_tmux(ld_path, cmd_safe)
        ok, detail = wait_for_ready(timeout_sec=240)
        if not ok:
            run(f"tail -n 60 {shlex.quote(LOG_FILE)} || true", check=False)
            raise RuntimeError(f"llama-server failed to start even in conservative mode: {detail}")

    print("=== READY: /v1/models ===", flush=True)
    print(detail, flush=True)
    run("nvidia-smi --query-gpu=name,memory.used,memory.total,utilization.gpu --format=csv", check=False)
    print(f"DEPLOY_OK repo={used_repo} tier={profile['tier']} remote_port={REMOTE_PORT} alias={MODEL_ALIAS}", flush=True)


if __name__ == "__main__":
    main()
