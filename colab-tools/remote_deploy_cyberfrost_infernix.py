#!/usr/bin/env python3
"""Colab G4 Blackwell (sm_120a) deployer for Cyber-Frost-35B-NVFP4 on Infernix.

Verified live on Colab G4 (RTX PRO 6000 Blackwell 96GB, driver 580.82.07).
Supports two weight modes:
  1. Fast pull from a user's HuggingFace repo (CYBERFROST_INFERNIX_HF_REPO, optional HF_TOKEN)
     containing pre-converted .infernix + .ngram files (~2 min, no conversion needed).
  2. Auto-convert from Blackfrost-AI/Cyber-Frost-35B-NVFP4 (including built-in dflash2/ + Vision)
     using Wallawalla47/Infernix tools.convert (recipe qwen4_35b_a3b_nvfp4_dense8 + --proposal
     + --screen-heads) and Qwen/Qwen4-35B-A3B tokenizer-compat resources.
Binds strictly to 127.0.0.1:18081 (single-GPU exclusive, maps to local 127.0.0.1:8080).
"""

import glob
import os
import shlex
import shutil
import subprocess
import time
from typing import Optional, Sequence
import urllib.error
import urllib.request
import zipfile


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


def _parse_bool_env(name: str, default: bool) -> bool:
    raw = (os.environ.get(name) or "").strip().lower()
    if not raw:
        return default
    if raw in ("1", "true", "yes", "on"):
        return True
    if raw in ("0", "false", "no", "off"):
        return False
    raise ValueError(f"Environment variable {name} must be a boolean (0/1/true/false), got {raw!r}")


WORK_DIR = "/content/infernix-work"
REPO_DIR = os.path.join(WORK_DIR, "Infernix")
BUILD_DIR = os.path.join(WORK_DIR, "build")
DIST_DIR = os.path.join(WORK_DIR, "dist")
MODEL_DIR = os.path.join(WORK_DIR, "models", "cyberfrost-nvfp4")
SRC_MODEL_DIR = os.path.join(WORK_DIR, "src-cyberfrost-nvfp4")
REUSE_SGLANG_MODEL_DIR = "/content/sglang-work/model"
TOKENIZER_COMPAT_DIR = os.path.join(WORK_DIR, "qwen4-tokenizer-compat")
LOG_FILE = os.path.join(WORK_DIR, "cyberfrost-serve.log")
LOG_MAX_BYTES = 5 * 1024 * 1024
CACHE_TAR_NAME = "infernix-serve-sm120a.tar.gz"
ARTIFACT_NAME = "Cyber-Frost-35B-NVFP4-Dense8-Infernix.infernix"
NGRAM_NAME = "Cyber-Frost-35B-NVFP4-Infernix.ngram"

CACHE_TAR = (os.environ.get("INFERNIX_CACHE_TAR") or "").strip() or os.path.join(WORK_DIR, CACHE_TAR_NAME)
REMOTE_PORT = _parse_int_env("REMOTE_PORT", "18081", min_value=1, fallback_names=("INFERNIX_PORT",))
MODEL_ID = _get_env_with_fallbacks("INFERNIX_MODEL_ID", ("MODEL_ALIAS",)) or "Cyber-Frost-35B"
MAX_CONCURRENCY = _parse_int_env("MAX_CONCURRENCY", "4", min_value=1, fallback_names=("INFERNIX_CONCURRENCY",))
VRAM_HEADROOM_MIB = _parse_int_or_auto_env(
    "VRAM_HEADROOM_MIB",
    "512",
    min_value=0,
    fallback_names=("INFERNIX_VRAM_HEADROOM_MIB", "INFERNIX_HEADROOM_MIB"),
)
HOST_CONTEXT_MIB = _parse_int_or_auto_env("INFERNIX_HOST_CONTEXT_MIB", "auto", min_value=0)
RAM_FREE_MIB = _parse_int_env("INFERNIX_RAM_FREE_MIB", "16384", min_value=0)
NGRAM_RESIDENCY = _parse_choice_env("INFERNIX_NGRAM_RESIDENCY", "ram", ("auto", "ram", "volume"))
MAX_CONTEXT = _parse_int_or_auto_env("INFERNIX_MAX_CONTEXT", "auto", min_value=1)
KV_CAPACITY = _parse_int_or_auto_env("INFERNIX_KV_CAPACITY", "6291456", min_value=1)
KV_DTYPE = _parse_choice_env("INFERNIX_KV_DTYPE", "int8", ("int8", "bf16", "bf16p", "fp8"))
PENDING_TIMEOUT_MS = _parse_int_env("INFERNIX_PENDING_TIMEOUT_MS", "120000", min_value=1)
NGRAM_DRAFT_TOKENS = _parse_int_env("INFERNIX_NGRAM_DRAFT_TOKENS", "15", min_value=0)
NGRAM_MIN_MATCH = _parse_int_env("INFERNIX_NGRAM_MIN_MATCH", "10", min_value=0)
NGRAM_TREE_NODES = _parse_int_env("INFERNIX_NGRAM_TREE_NODES", "16", min_value=0)
NGRAM_ARCHIVE_MIB = _parse_int_env("INFERNIX_NGRAM_ARCHIVE_MIB", "0", min_value=0)
NGRAM_NATIVE_SESSIONS = _parse_bool_env("INFERNIX_NGRAM_NATIVE_SESSIONS", False)
PREFILL_SPLIT_WORKSPACE_MIB = _parse_int_env("INFERNIX_PREFILL_SPLIT_WORKSPACE_MIB", "384", min_value=0)
A8_ACTIVATIONS = _parse_bool_env("INFERNIX_A8_ACTIVATIONS", True)
REASONING_LOOP = _parse_choice_env("INFERNIX_REASONING_LOOP", "conclude", ("off", "stop", "conclude"))
CACHE_TOOL_HOLD_SECS = _parse_int_env("INFERNIX_CACHE_TOOL_HOLD_SECS", "0", min_value=0)

PREBUILT_HF_REPO = (os.environ.get("CYBERFROST_INFERNIX_HF_REPO") or "").strip()
HF_TOKEN = (os.environ.get("HF_TOKEN") or "").strip() or None
SOURCE_HF_REPO = (os.environ.get("CYBERFROST_SOURCE_REPO") or "").strip() or "Blackfrost-AI/Cyber-Frost-35B-NVFP4"
TOKENIZER_COMPAT_REPO = (os.environ.get("TOKENIZER_COMPAT_REPO") or "").strip() or "Qwen/Qwen4-35B-A3B"
CONVERT_RECIPE = (os.environ.get("INFERNIX_RECIPE") or "").strip() or "qwen4_35b_a3b_nvfp4_dense8"
GDRIVE_RCLONE_CONF = (os.environ.get("GDRIVE_RCLONE_CONF") or "").strip()
GDRIVE_REMOTE = (os.environ.get("GDRIVE_REMOTE") or "").strip() or "gdrive"
GDRIVE_ROOT = (os.environ.get("GDRIVE_ROOT") or "").strip().strip("/") or "Colab-Models"
RCLONE_VERSION = "v1.76.1"
PDFIUM_URL = "https://github.com/bblanchon/pdfium-binaries/releases/download/chromium%2F8152/pdfium-linux-x64.tgz"


def run(cmd: str, check: bool = True, cwd: Optional[str] = None):
    print(f"$ {cmd}", flush=True)
    return subprocess.run(cmd, shell=True, check=check, text=True, cwd=cwd)


def gdrive_enabled() -> bool:
    return bool(GDRIVE_RCLONE_CONF and os.path.isfile(GDRIVE_RCLONE_CONF))


def ensure_rclone() -> Optional[str]:
    found = shutil.which("rclone")
    if found:
        return found
    try:
        url = f"https://github.com/rclone/rclone/releases/download/{RCLONE_VERSION}/rclone-{RCLONE_VERSION}-linux-amd64.zip"
        zip_path = "/tmp/rclone_auto.zip"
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
        print(f"[WARN] Failed to install rclone for Google Drive pull ({exc}); will fall back.", flush=True)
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
    print(f"[WARN] [GDrive] Pull failed (rc={proc.returncode}) for {remote_src}; will fall back.", flush=True)
    return False


def ensure_infernix_repo():
    if not os.path.exists(os.path.join(REPO_DIR, "tools", "convert", "__main__.py")):
        run(
            f"git clone --depth 1 --branch main https://github.com/Wallawalla47/Infernix.git {shlex.quote(REPO_DIR)}"
        )


def ensure_binaries() -> str:
    serve_bin = os.path.join(DIST_DIR, "bin", "infernix-serve")
    compat_ptx = "/usr/local/cuda-13.4/compat/libnvidia-ptxjitcompiler.so.1"

    if CACHE_TAR and not os.path.exists(CACHE_TAR) and not os.path.exists(serve_bin) and gdrive_enabled():
        bin_names = gdrive_list_names("02-binaries-and-caches")
        if CACHE_TAR_NAME in bin_names:
            gdrive_copy(f"02-binaries-and-caches/{CACHE_TAR_NAME}", CACHE_TAR, is_file=True)

    if CACHE_TAR and os.path.exists(CACHE_TAR):
        if not os.path.exists(serve_bin):
            os.makedirs(DIST_DIR, exist_ok=True)
            run(f"tar -xzf {shlex.quote(CACHE_TAR)} -C {shlex.quote(DIST_DIR)}")
        # cuda-compat-13-4 is required so libnvidia-ptxjitcompiler.so.1 matches libcuda.so.615.71.10
        if not os.path.exists(compat_ptx) or subprocess.run("command -v tmux >/dev/null 2>&1", shell=True).returncode != 0:
            apt_res = run(
                "DEBIAN_FRONTEND=noninteractive apt-get update -qq && "
                "DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "
                "cuda-compat-13-4 libavcodec60 libavformat60 libavutil58 libswscale7 "
                "libcurl4t64 libjpeg-turbo8 tmux",
                check=False,
            )
            if apt_res.returncode != 0:
                print(
                    f"[WARN] apt-get runtime/cuda-compat install exited with {apt_res.returncode}",
                    flush=True,
                )
        if os.path.exists(serve_bin):
            return serve_bin

    if os.path.exists(serve_bin) and os.path.exists(compat_ptx):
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
        run(
            f"wget -q -O /tmp/pdfium.tgz {shlex.quote(PDFIUM_URL)} && "
            "tar -xzf /tmp/pdfium.tgz -C /opt/pdfium && rm -f /tmp/pdfium.tgz"
        )
    ensure_infernix_repo()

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


def _find_converted_pair(directory: str) -> tuple[Optional[str], Optional[str]]:
    if not os.path.isdir(directory):
        return None, None
    preferred_inf = os.path.join(directory, ARTIFACT_NAME)
    preferred_ng = os.path.join(directory, NGRAM_NAME)
    if (
        os.path.isfile(preferred_inf)
        and os.path.getsize(preferred_inf) > 10_000_000_000
        and os.path.isfile(preferred_ng)
        and os.path.getsize(preferred_ng) > 10_000_000_000
    ):
        return preferred_inf, preferred_ng

    infs = sorted(
        p for p in glob.glob(os.path.join(directory, "*.infernix")) if os.path.getsize(p) > 10_000_000_000
    )
    ngs = sorted(
        p for p in glob.glob(os.path.join(directory, "*.ngram")) if os.path.getsize(p) > 10_000_000_000
    )
    if infs and ngs:
        return infs[0], ngs[0]
    return None, None


def _has_complete_source_checkpoint(directory: str) -> bool:
    if not os.path.isdir(directory):
        return False
    shards = glob.glob(os.path.join(directory, "model-*-of-00011.safetensors"))
    return (
        len(shards) >= 11
        and os.path.isfile(os.path.join(directory, "config.json"))
        and os.path.isfile(os.path.join(directory, "dflash2", "model.safetensors"))
        and os.path.isfile(os.path.join(directory, "dflash2", "config.json"))
    )


def ensure_artifacts() -> tuple[str, str]:
    os.makedirs(MODEL_DIR, exist_ok=True)
    os.environ["HF_XET_HIGH_PERFORMANCE"] = "1"

    # 1. Reuse already-present local artifacts on this VM
    artifact, ngram = _find_converted_pair(MODEL_DIR)
    if artifact and ngram:
        print(f"=== Reusing existing Infernix artifacts: {artifact} + {ngram} ===", flush=True)
        return artifact, ngram

    # 1b. Priority 1: pull pre-converted .infernix + .ngram from user's Google Drive
    if gdrive_enabled():
        gd_files = gdrive_list_names("01-infernix-cyberfrost-nvfp4")
        has_inf = any(n.endswith(".infernix") for n in gd_files)
        has_ng = any(n.endswith(".ngram") for n in gd_files)
        if has_inf and has_ng:
            if gdrive_copy("01-infernix-cyberfrost-nvfp4", MODEL_DIR, is_file=False):
                artifact, ngram = _find_converted_pair(MODEL_DIR)
                if artifact and ngram:
                    print(f"=== [GDrive] Pre-converted Infernix artifacts ready: {artifact} + {ngram} ===", flush=True)
                    return artifact, ngram
                print("[WARN] [GDrive] Pulled 01-infernix-cyberfrost-nvfp4 but valid *.infernix + *.ngram missing; falling back.", flush=True)
        else:
            print("[info] [GDrive] 01-infernix-cyberfrost-nvfp4 not found on Drive; trying next source.", flush=True)

    from huggingface_hub import snapshot_download

    # 2. Fast path: pull pre-converted .infernix + .ngram from user's HF repo
    if PREBUILT_HF_REPO:
        print(
            f"=== Downloading pre-converted Infernix artifacts from {PREBUILT_HF_REPO} -> {MODEL_DIR} ===",
            flush=True,
        )
        t0 = time.time()
        snapshot_download(
            repo_id=PREBUILT_HF_REPO,
            local_dir=MODEL_DIR,
            token=HF_TOKEN,
            allow_patterns=["*.infernix", "*.ngram", "*.conversion.json", "config.json"],
        )
        artifact, ngram = _find_converted_pair(MODEL_DIR)
        if not artifact or not ngram:
            raise RuntimeError(
                f"Downloaded repo {PREBUILT_HF_REPO} into {MODEL_DIR}, but could not find valid *.infernix + *.ngram files."
            )
        print(f"=== Pre-converted artifacts ready in {time.time() - t0:.1f}s ===", flush=True)
        return artifact, ngram

    # 3. Auto-convert path: download Blackfrost-AI/Cyber-Frost-35B-NVFP4 (or reuse /content/sglang-work/model)
    if _has_complete_source_checkpoint(REUSE_SGLANG_MODEL_DIR):
        src_dir = REUSE_SGLANG_MODEL_DIR
        print(f"=== Reusing complete source checkpoint at {src_dir} ===", flush=True)
    elif _has_complete_source_checkpoint(SRC_MODEL_DIR):
        src_dir = SRC_MODEL_DIR
        print(f"=== Reusing complete source checkpoint at {src_dir} ===", flush=True)
    else:
        src_dir = SRC_MODEL_DIR
        os.makedirs(src_dir, exist_ok=True)
        pulled_src = False
        if gdrive_enabled() and SOURCE_HF_REPO == "Blackfrost-AI/Cyber-Frost-35B-NVFP4":
            gd_src = gdrive_list_names("04-sglang-cyberfrost-nvfp4-source")
            if "config.json" in gd_src:
                if gdrive_copy("04-sglang-cyberfrost-nvfp4-source", src_dir, is_file=False):
                    pulled_src = _has_complete_source_checkpoint(src_dir)
                    if not pulled_src:
                        print("[WARN] [GDrive] Source checkpoint incomplete after pull; falling back to HuggingFace.", flush=True)
        if not pulled_src:
            print(f"=== Downloading {SOURCE_HF_REPO} -> {src_dir} (HF_XET_HIGH_PERFORMANCE=1) ===", flush=True)
            t_dl = time.time()
            snapshot_download(
                repo_id=SOURCE_HF_REPO,
                local_dir=src_dir,
                token=HF_TOKEN,
            )
            if not _has_complete_source_checkpoint(src_dir):
                raise RuntimeError(f"Source checkpoint in {src_dir} is incomplete after download.")
            print(f"=== Source checkpoint downloaded in {time.time() - t_dl:.1f}s ===", flush=True)

    # Fetch Qwen4 tokenizer-compat files (tiktoken.model & encoding_qwen4.py are byte-identical)
    compat_sub = os.path.join(TOKENIZER_COMPAT_DIR, "tokenizer-compat")
    if not all(
        os.path.isfile(os.path.join(compat_sub, fn))
        for fn in ("tokenizer.json", "tokenizer_config.json", "chat_template.jinja")
    ):
        os.makedirs(compat_sub, exist_ok=True)
        pulled_tok = False
        if gdrive_enabled() and "tokenizer.json" in gdrive_list_names("03-tokenizer-compat"):
            if gdrive_copy("03-tokenizer-compat", compat_sub, is_file=False):
                pulled_tok = all(
                    os.path.isfile(os.path.join(compat_sub, fn))
                    for fn in ("tokenizer.json", "tokenizer_config.json", "chat_template.jinja")
                )
        if not pulled_tok:
            print(f"=== Downloading Qwen4 tokenizer-compat from {TOKENIZER_COMPAT_REPO} ===", flush=True)
            snapshot_download(
                repo_id=TOKENIZER_COMPAT_REPO,
                local_dir=TOKENIZER_COMPAT_DIR,
                allow_patterns=[
                    "tokenizer-compat/tokenizer.json",
                    "tokenizer-compat/tokenizer_config.json",
                    "tokenizer-compat/chat_template.jinja",
                ],
            )

    ensure_infernix_repo()

    out_artifact = os.path.join(MODEL_DIR, ARTIFACT_NAME)
    out_ngram = os.path.join(MODEL_DIR, NGRAM_NAME)
    dflash2_dir = os.path.join(src_dir, "dflash2")
    print(f"=== Converting {src_dir} with recipe {CONVERT_RECIPE} ===", flush=True)
    t_conv = time.time()
    convert_cmd = " ".join(
        [
            "python3", "-u", "-m", "tools.convert",
            "--model", shlex.quote(src_dir),
            "--recipe", shlex.quote(CONVERT_RECIPE),
            "--components", "text,vision,mtp,dflash2",
            "--source", shlex.quote(f"dflash2={dflash2_dir}"),
            "--resource", shlex.quote(f"tokenizer.json={os.path.join(compat_sub, 'tokenizer.json')}"),
            "--resource", shlex.quote(f"tokenizer_config.json={os.path.join(compat_sub, 'tokenizer_config.json')}"),
            "--resource", shlex.quote(f"chat_template.jinja={os.path.join(compat_sub, 'chat_template.jinja')}"),
            "--proposal",
            "--screen-heads",
            "--device", "cuda",
            "--name", "Cyber-Frost-35B-NVFP4-Dense8-Infernix",
            "--out", shlex.quote(out_artifact),
            "--ngram-out", shlex.quote(out_ngram),
        ]
    )
    run(convert_cmd, cwd=REPO_DIR)
    print(f"=== Conversion complete in {time.time() - t_conv:.1f}s ===", flush=True)
    return out_artifact, out_ngram


def rotate_log(log_path: str, max_bytes: int = LOG_MAX_BYTES):
    if os.path.exists(log_path) and os.path.getsize(log_path) >= max_bytes:
        os.replace(log_path, f"{log_path}.1")


def stop_conflicting_services():
    for sess in ("llama", "cyberfrost", "infernix", "cyberfrost-infernix"):
        run(f"tmux kill-session -t ={sess} 2>/dev/null || true", check=False)
    run("pkill -TERM -x infernix-serve 2>/dev/null || true", check=False)
    run("pkill -TERM -x llama-server 2>/dev/null || true", check=False)
    run("pkill -f '[s]glang.launch_server' 2>/dev/null || true", check=False)
    for i in range(30):
        chk = subprocess.run("pgrep -x infernix-serve >/dev/null 2>&1", shell=True)
        if chk.returncode != 0:
            break
        if i % 5 == 0:
            print(f"waiting old infernix-serve teardown ({i}s)...", flush=True)
        time.sleep(1.0)
    if subprocess.run("pgrep -x infernix-serve >/dev/null 2>&1", shell=True).returncode == 0:
        run("pkill -KILL -x infernix-serve 2>/dev/null || true", check=False)
        for _ in range(15):
            if subprocess.run("pgrep -x infernix-serve >/dev/null 2>&1", shell=True).returncode != 0:
                break
            time.sleep(1.0)
    time.sleep(1.5)


def main():
    os.makedirs(WORK_DIR, exist_ok=True)
    run("command -v tmux >/dev/null 2>&1 || (DEBIAN_FRONTEND=noninteractive apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq tmux)")
    gpu_info = subprocess.check_output(
        "nvidia-smi --query-gpu=name,compute_cap,memory.total --format=csv,noheader",
        shell=True,
        text=True,
    ).strip()
    print(f"=== GPU: {gpu_info} ===", flush=True)
    gd_label = f"{GDRIVE_REMOTE}:{GDRIVE_ROOT}" if gdrive_enabled() else "(disabled)"
    print(
        "=== Cyber-Frost Infernix Config: "
        f"port={REMOTE_PORT} model_id={MODEL_ID} concurrency={MAX_CONCURRENCY} "
        f"headroom_mib={VRAM_HEADROOM_MIB} host_context_mib={HOST_CONTEXT_MIB} "
        f"ram_free_mib={RAM_FREE_MIB} ngram_residency={NGRAM_RESIDENCY} "
        f"max_context={MAX_CONTEXT} kv_capacity={KV_CAPACITY} kv_dtype={KV_DTYPE} "
        f"ngram_draft={NGRAM_DRAFT_TOKENS} ngram_min={NGRAM_MIN_MATCH} "
        f"ngram_tree={NGRAM_TREE_NODES} ngram_arch_mib={NGRAM_ARCHIVE_MIB} "
        f"ngram_native={int(NGRAM_NATIVE_SESSIONS)} "
        f"prefill_split_mib={PREFILL_SPLIT_WORKSPACE_MIB} a8={int(A8_ACTIVATIONS)} "
        f"reasoning_loop={REASONING_LOOP} cache_tool_hold={CACHE_TOOL_HOLD_SECS}s "
        f"gdrive={gd_label} hf_repo={PREBUILT_HF_REPO or '(auto-convert)'} ===",
        flush=True,
    )

    try:
        serve_bin = ensure_binaries()
        artifact, ngram = ensure_artifacts()
    finally:
        if GDRIVE_RCLONE_CONF and GDRIVE_RCLONE_CONF.startswith("/tmp/") and os.path.isfile(GDRIVE_RCLONE_CONF):
            try:
                os.remove(GDRIVE_RCLONE_CONF)
            except OSError:
                pass
    stop_conflicting_services()

    # Keep /usr/local/cuda-13.4/compat FIRST so libcuda.so.1 and libnvidia-ptxjitcompiler.so.1 match 615.71.10
    ld_path = (
        f"/usr/local/cuda-13.4/compat:{DIST_DIR}/lib:"
        "/usr/local/cuda-13.4/targets/x86_64-linux/lib:/opt/pdfium/lib"
    )
    rotate_log(LOG_FILE)
    serve_args = [
        shlex.quote(serve_bin),
        shlex.quote(artifact),
        "--ngram-volume", shlex.quote(ngram),
        "--ngram-residency", shlex.quote(NGRAM_RESIDENCY),
        "--host-context-mib", shlex.quote(HOST_CONTEXT_MIB),
        "--ram-free-mib", str(RAM_FREE_MIB),
        "--max-context", shlex.quote(MAX_CONTEXT),
        "--max-concurrency", str(MAX_CONCURRENCY),
        "--kv-capacity", shlex.quote(KV_CAPACITY),
        "--vram-headroom-mib", shlex.quote(VRAM_HEADROOM_MIB),
        "--kv-dtype", shlex.quote(KV_DTYPE),
        "--pending-timeout-ms", str(PENDING_TIMEOUT_MS),
        "--spec", "dflash2",
        "--draft-tokens", "auto",
        "--lm-head-draft",
        "--vision",
        "--vision-offload", "off",
    ]
    if NGRAM_DRAFT_TOKENS > 0:
        serve_args.extend(["--ngram-draft-tokens", str(NGRAM_DRAFT_TOKENS)])
        if NGRAM_MIN_MATCH > 0:
            serve_args.extend(["--ngram-min-match", str(NGRAM_MIN_MATCH)])
        if NGRAM_TREE_NODES > 0:
            serve_args.extend(["--ngram-tree-nodes", str(NGRAM_TREE_NODES)])
        if NGRAM_ARCHIVE_MIB > 0:
            serve_args.extend(["--ngram-archive-mib", str(NGRAM_ARCHIVE_MIB)])
            if NGRAM_NATIVE_SESSIONS:
                serve_args.append("--ngram-native-sessions")
    if PREFILL_SPLIT_WORKSPACE_MIB > 0:
        serve_args.extend(["--prefill-split-workspace-mib", str(PREFILL_SPLIT_WORKSPACE_MIB)])
    if A8_ACTIVATIONS:
        serve_args.append("--a8-activations")
    if REASONING_LOOP != "off":
        serve_args.extend(["--reasoning-loop", shlex.quote(REASONING_LOOP)])
    if CACHE_TOOL_HOLD_SECS > 0:
        serve_args.extend(["--cache-tool-hold-secs", str(CACHE_TOOL_HOLD_SECS)])
    serve_args.extend([
        "--model-id", shlex.quote(MODEL_ID),
        "--any-model-name",
        "--host", "127.0.0.1",
        "--port", str(REMOTE_PORT),
    ])

    run_sh = os.path.join(WORK_DIR, "run_cyberfrost_infernix.sh")
    with open(run_sh, "w", encoding="utf-8", newline="\n") as fh:
        fh.write("#!/usr/bin/env bash\nset -o pipefail\n")
        fh.write(f"export LD_LIBRARY_PATH={shlex.quote(ld_path)}:${{LD_LIBRARY_PATH:-}}\n")
        fh.write(
            f"printf '=== [%s] starting cyberfrost infernix-serve ===\\n' \"$(date -Is)\" >> {shlex.quote(LOG_FILE)}\n"
        )
        fh.write(f"{' '.join(serve_args)} 2>&1 | tee -a {shlex.quote(LOG_FILE)}\n")
    os.chmod(run_sh, 0o755)
    run(f"tmux new-session -d -s cyberfrost-infernix {shlex.quote(run_sh)}")

    url = f"http://127.0.0.1:{REMOTE_PORT}/v1/models"
    last_err = "no response yet"
    for _ in range(90):
        time.sleep(2)
        chk = subprocess.run("tmux has-session -t =cyberfrost-infernix 2>/dev/null", shell=True)
        if chk.returncode != 0:
            run(f"tail -n 60 {shlex.quote(LOG_FILE)} || true", check=False)
            raise RuntimeError("tmux session 'cyberfrost-infernix' exited prematurely; see cyberfrost-serve.log tail above.")
        try:
            with urllib.request.urlopen(url, timeout=3) as resp:
                if resp.status == 200:
                    print("=== READY ===\n" + resp.read().decode("utf-8"), flush=True)
                    print(f"CYBERFROST_INFERNIX_DEPLOY_OK port={REMOTE_PORT} model_id={MODEL_ID}", flush=True)
                    return
        except (urllib.error.URLError, OSError, TimeoutError) as exc:
            last_err = str(exc)

    run(f"tail -n 60 {shlex.quote(LOG_FILE)} || true", check=False)
    raise RuntimeError(f"Timed out waiting for infernix-serve on {url} (last error: {last_err})")


if __name__ == "__main__":
    main()
