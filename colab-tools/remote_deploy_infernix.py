#!/usr/bin/env python3
"""Colab G4 Blackwell (sm_120a) deployer for Mode B: Infernix + Heretic NVFP4.

Verified live on Colab G4 (RTX PRO 6000 Blackwell 96GB, driver 580.82.07).
Supports extracting a cached prebuilt tarball (INFERNIX_CACHE_TAR) or building
from Wallawalla47/Infernix main branch using CUDA 13.4 + Ninja + PDFium.
Binds strictly to 127.0.0.1:18080 (runs cleanly alongside Mode A on 18081).
"""

import os
import shlex
import subprocess
import time
from typing import Optional, Sequence
import urllib.error
import urllib.request


def _get_env_with_fallbacks(name: str, fallback_names: Sequence[str] = ()) -> str:
    for key in (name,) + tuple(fallback_names):
        val = (os.environ.get(key) or "").strip()
        if val:
            return val
    return ""


def _parse_int_env(
    name: str,
    default: str,
    min_value: Optional[int] = None,
    fallback_names: Sequence[str] = (),
) -> int:
    raw = _get_env_with_fallbacks(name, fallback_names) or default
    try:
        value = int(raw)
    except ValueError as exc:
        raise ValueError(f"Environment variable {name} must be an integer, got {raw!r}") from exc
    if min_value is not None and value < min_value:
        raise ValueError(f"Environment variable {name} must be >= {min_value}, got {value}")
    return value


def _parse_int_or_auto_env(
    name: str,
    default: str,
    min_value: int = 0,
    fallback_names: Sequence[str] = (),
) -> str:
    raw = (_get_env_with_fallbacks(name, fallback_names) or default).lower()
    if raw == "auto":
        return "auto"
    try:
        value = int(raw)
    except ValueError as exc:
        raise ValueError(f"Environment variable {name} must be 'auto' or an integer, got {raw!r}") from exc
    if value < min_value:
        raise ValueError(f"Environment variable {name} must be >= {min_value} or 'auto', got {value}")
    return str(value)


def _parse_choice_env(name: str, default: str, choices: Sequence[str]) -> str:
    raw = ((os.environ.get(name) or "").strip() or default).lower()
    if raw not in choices:
        raise ValueError(f"Environment variable {name} must be one of {list(choices)}, got {raw!r}")
    return raw


WORK_DIR = "/content/infernix-work"
REPO_DIR = os.path.join(WORK_DIR, "Infernix")
BUILD_DIR = os.path.join(WORK_DIR, "build")
DIST_DIR = os.path.join(WORK_DIR, "dist")
MODEL_DIR = os.path.join(WORK_DIR, "models", "heretic-nvfp4")
LOG_FILE = os.path.join(WORK_DIR, "serve.log")
LOG_MAX_BYTES = 5 * 1024 * 1024
CACHE_TAR_NAME = "infernix-serve-sm120a.tar.gz"

CACHE_TAR = (os.environ.get("INFERNIX_CACHE_TAR") or "").strip() or os.path.join(WORK_DIR, CACHE_TAR_NAME)
REMOTE_PORT = _parse_int_env("INFERNIX_PORT", "18080", min_value=1, fallback_names=("REMOTE_PORT",))
MODEL_ID = (os.environ.get("INFERNIX_MODEL_ID") or "").strip() or "Qwen4-35B-A3B-Heretic-NVFP4"
MAX_CONCURRENCY = _parse_int_env("INFERNIX_CONCURRENCY", "2", min_value=1, fallback_names=("MAX_CONCURRENCY",))
VRAM_HEADROOM_MIB = _parse_int_or_auto_env(
    "INFERNIX_HEADROOM_MIB",
    "4096",
    min_value=0,
    fallback_names=("INFERNIX_VRAM_HEADROOM_MIB", "VRAM_HEADROOM_MIB"),
)
HOST_CONTEXT_MIB = _parse_int_or_auto_env("INFERNIX_HOST_CONTEXT_MIB", "32768", min_value=0)
RAM_FREE_MIB = _parse_int_env("INFERNIX_RAM_FREE_MIB", "65536", min_value=0)
NGRAM_RESIDENCY = _parse_choice_env("INFERNIX_NGRAM_RESIDENCY", "ram", ("auto", "ram", "volume"))
MAX_CONTEXT = _parse_int_or_auto_env("INFERNIX_MAX_CONTEXT", "auto", min_value=1)
PENDING_TIMEOUT_MS = _parse_int_env("INFERNIX_PENDING_TIMEOUT_MS", "120000", min_value=1)

MODEL_REPO = "yanauto/Qwen4-35B-A3B-Heretic-NVFP4-Dense8-Infernix"
PDFIUM_URL = "https://github.com/bblanchon/pdfium-binaries/releases/download/chromium%2F8152/pdfium-linux-x64.tgz"


def run(cmd: str, check: bool = True):
    print(f"$ {cmd}", flush=True)
    return subprocess.run(cmd, shell=True, check=check, text=True)


def ensure_binaries():
    serve_bin = os.path.join(DIST_DIR, "bin", "infernix-serve")
    if os.path.exists(serve_bin):
        return serve_bin

    if CACHE_TAR and os.path.exists(CACHE_TAR):
        os.makedirs(DIST_DIR, exist_ok=True)
        run(f"tar -xzf {shlex.quote(CACHE_TAR)} -C {shlex.quote(DIST_DIR)}")
        # Ensure runtime ffmpeg/jpeg/curl shared libraries exist
        apt_res = run(
            "DEBIAN_FRONTEND=noninteractive apt-get update -qq && "
            "DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "
            "libavcodec60 libavformat60 libavutil58 libswscale7 libcurl4t64 libjpeg-turbo8 tmux",
            check=False,
        )
        if apt_res.returncode != 0:
            print(
                f"[WARN] apt-get runtime library install exited with code {apt_res.returncode}; "
                "proceeding with cached binary, check shared libraries if infernix-serve fails to start.",
                flush=True,
            )
        if os.path.exists(serve_bin):
            return serve_bin

    run(
        "DEBIAN_FRONTEND=noninteractive apt-get update -qq && "
        "DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "
        "cuda-toolkit-13-4 cuda-compat-13-4 ninja-build pkg-config tmux "
        "libavcodec-dev libavformat-dev libavutil-dev libswscale-dev "
        "libcurl4-openssl-dev libjpeg-turbo8-dev"
    )
    if not os.path.exists("/opt/pdfium/lib"):
        run("mkdir -p /opt/pdfium")
        run(f"wget -q -O /tmp/pdfium.tgz {shlex.quote(PDFIUM_URL)} && tar -xzf /tmp/pdfium.tgz -C /opt/pdfium && rm -f /tmp/pdfium.tgz")
    if not os.path.exists(REPO_DIR):
        run(f"git clone --depth 1 --branch main https://github.com/Wallawalla47/Infernix.git {shlex.quote(REPO_DIR)}")

    run(
        f"cmake -S {shlex.quote(REPO_DIR)} -B {shlex.quote(BUILD_DIR)} -G Ninja "
        "-DCMAKE_BUILD_TYPE=Release -DCMAKE_CUDA_ARCHITECTURES=120a "
        "-DCMAKE_CUDA_COMPILER=/usr/local/cuda-13.4/bin/nvcc "
        "-DCUDAToolkit_ROOT=/usr/local/cuda-13.4 "
        "-DINFERNIX_BUILD_APPS=ON -DBUILD_TESTING=OFF -DINFERNIX_BUILD_BENCHMARKS=OFF "
        "-DPDFIUM_ROOT=/opt/pdfium"
    )
    run(f"cmake --build {shlex.quote(BUILD_DIR)} --parallel --target infernix infernix-serve")

    os.makedirs(os.path.join(DIST_DIR, "bin"), exist_ok=True)
    os.makedirs(os.path.join(DIST_DIR, "lib"), exist_ok=True)
    run(f"cp -L {BUILD_DIR}/apps/infernix {BUILD_DIR}/apps/infernix-serve {DIST_DIR}/bin/")
    run(f"cp -a /opt/pdfium/lib/libpdfium.so* {DIST_DIR}/lib/ 2>/dev/null || true", check=False)
    run(f"cp -a /usr/local/cuda-13.4/targets/x86_64-linux/lib/libcudart.so* {DIST_DIR}/lib/ 2>/dev/null || true", check=False)
    run(f"cp -a /usr/local/cuda-13.4/targets/x86_64-linux/lib/libcublas*.so* {DIST_DIR}/lib/ 2>/dev/null || true", check=False)
    run(f"cp -a /usr/local/cuda-13.4/targets/x86_64-linux/lib/libnvrtc*.so* {DIST_DIR}/lib/ 2>/dev/null || true", check=False)
    run(f"cp -a /usr/local/cuda-13.4/compat/libcuda.so* {DIST_DIR}/lib/ 2>/dev/null || true", check=False)
    run(f"tar -czf {shlex.quote(os.path.join(WORK_DIR, CACHE_TAR_NAME))} -C {shlex.quote(DIST_DIR)} .")
    return serve_bin


def download_weights():
    os.makedirs(MODEL_DIR, exist_ok=True)
    os.environ["HF_XET_HIGH_PERFORMANCE"] = "1"
    from huggingface_hub import snapshot_download

    snapshot_download(
        repo_id=MODEL_REPO,
        local_dir=MODEL_DIR,
        allow_patterns=[
            "Qwen4-35B-A3B-Heretic-NVFP4-Dense8-Infernix.infernix",
            "Qwen4-35B-A3B-NVFP4-Infernix.ngram",
            "config.json",
        ],
    )
    return (
        os.path.join(MODEL_DIR, "Qwen4-35B-A3B-Heretic-NVFP4-Dense8-Infernix.infernix"),
        os.path.join(MODEL_DIR, "Qwen4-35B-A3B-NVFP4-Infernix.ngram"),
    )


def rotate_log(log_path: str, max_bytes: int = LOG_MAX_BYTES):
    if os.path.exists(log_path) and os.path.getsize(log_path) >= max_bytes:
        os.replace(log_path, f"{log_path}.1")


def main():
    os.makedirs(WORK_DIR, exist_ok=True)
    run("command -v tmux >/dev/null 2>&1 || (apt-get update -qq && apt-get install -y -qq tmux)")
    gpu_info = subprocess.check_output(
        "nvidia-smi --query-gpu=name,compute_cap,memory.total --format=csv,noheader",
        shell=True,
        text=True,
    ).strip()
    print(f"=== GPU: {gpu_info} ===", flush=True)
    print(
        "=== Infernix Config: "
        f"port={REMOTE_PORT} concurrency={MAX_CONCURRENCY} headroom_mib={VRAM_HEADROOM_MIB} "
        f"host_context_mib={HOST_CONTEXT_MIB} ram_free_mib={RAM_FREE_MIB} "
        f"ngram_residency={NGRAM_RESIDENCY} max_context={MAX_CONTEXT} "
        f"pending_timeout_ms={PENDING_TIMEOUT_MS} ===",
        flush=True,
    )
    serve_bin = ensure_binaries()
    artifact, ngram = download_weights()

    ld_path = (
        f"{DIST_DIR}/lib:/usr/local/cuda-13.4/compat:"
        "/usr/local/cuda-13.4/targets/x86_64-linux/lib:/opt/pdfium/lib"
    )
    rotate_log(LOG_FILE)
    run_sh = os.path.join(WORK_DIR, "run_infernix.sh")
    with open(run_sh, "w", encoding="utf-8", newline="\n") as fh:
        fh.write("#!/usr/bin/env bash\nset -o pipefail\n")
        fh.write(f"export LD_LIBRARY_PATH={shlex.quote(ld_path)}:${{LD_LIBRARY_PATH:-}}\n")
        fh.write(
            f"printf '=== [%s] starting infernix-serve ===\\n' \"$(date -Is)\" >> {shlex.quote(LOG_FILE)}\n"
        )
        fh.write(
            f"{shlex.quote(serve_bin)} {shlex.quote(artifact)} "
            f"--ngram-volume {shlex.quote(ngram)} --ngram-residency {shlex.quote(NGRAM_RESIDENCY)} "
            f"--host-context-mib {shlex.quote(HOST_CONTEXT_MIB)} --ram-free-mib {RAM_FREE_MIB} "
            f"--max-context {shlex.quote(MAX_CONTEXT)} --max-concurrency {MAX_CONCURRENCY} "
            f"--vram-headroom-mib {shlex.quote(VRAM_HEADROOM_MIB)} --kv-dtype int8 "
            f"--pending-timeout-ms {PENDING_TIMEOUT_MS} "
            "--spec dflash2 --draft-tokens auto --lm-head-draft "
            "--vision --vision-offload off "
            f"--model-id {shlex.quote(MODEL_ID)} --any-model-name "
            f"--host 127.0.0.1 --port {REMOTE_PORT} "
            f"2>&1 | tee -a {shlex.quote(LOG_FILE)}\n"
        )
    os.chmod(run_sh, 0o755)
    run("tmux kill-session -t infernix 2>/dev/null || true", check=False)
    run("pkill -x infernix-serve 2>/dev/null || true", check=False)
    time.sleep(1)
    run(f"tmux new-session -d -s infernix {shlex.quote(run_sh)}")

    url = f"http://127.0.0.1:{REMOTE_PORT}/v1/models"
    last_err = "no response yet"
    for _ in range(60):
        time.sleep(2)
        chk = subprocess.run("tmux has-session -t infernix 2>/dev/null", shell=True)
        if chk.returncode != 0:
            run(f"tail -n 60 {shlex.quote(LOG_FILE)} || true", check=False)
            raise RuntimeError("tmux session 'infernix' exited prematurely; see serve.log tail above.")
        try:
            with urllib.request.urlopen(url, timeout=3) as resp:
                if resp.status == 200:
                    print("=== READY ===\n" + resp.read().decode("utf-8"), flush=True)
                    print(f"INFERNIX_DEPLOY_OK port={REMOTE_PORT} model_id={MODEL_ID}", flush=True)
                    return
        except (urllib.error.URLError, OSError, TimeoutError) as exc:
            last_err = str(exc)
    run(f"tail -n 60 {shlex.quote(LOG_FILE)} || true", check=False)
    raise RuntimeError(f"Timed out waiting for infernix-serve on {url} (last error: {last_err})")


if __name__ == "__main__":
    main()
