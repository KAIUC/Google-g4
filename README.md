# Google-g4 — Windows + Colab G4 (RTX PRO 6000 96GB) + Infernix + OpenCode 一体化方案

本项目提供一套自包含的 **Windows 桌面算力控制台（ColabControl）** 与 **Colab G4 Blackwell (`sm_120a`) 全自动推理部署脚本库（`colab-tools`）**，将云端 96GB 显存的 **Cyber-Frost-35B-NVFP4** 通过仅绑定 `127.0.0.1` 的自愈 SSH 隧道映射至本机 `127.0.0.1:8080`，无缝对接 **OpenCode** 等本地 AI 编程客户端。

---

## 核心特性与 G4 实测指标

- **满血资源调优（RTX PRO 6000 96GB + 176GB Host RAM）**：
  - 显存热 KV 缓存池显式锁定 **`6M tokens`**（`--kv-capacity 6291456`，`int8` KV，稳态显存约 `90.3 / 95.6 GiB`，预留 `5.3 GiB` 防 OOM）。
  - 主机内存二级前缀缓存 **`~132 GiB`**（`--host-context-mib auto --ram-free-mib 16384`）。
  - **`4` 并发零排队**（`--max-concurrency 4`），支持多会话 / 子代理 / 后台 Compaction 同跑。
  - **DFlash2 + N-gram 树状混合推测解码**（`--spec dflash2 --ngram-draft-tokens 15 --ngram-min-match 10 --ngram-tree-nodes 16`）+ **`--a8-activations`**（Prefill 加速，Decode 保持 16-bit）+ **`--reasoning-loop conclude`**（防思考死循环）。
- **G4 真机实测表现**：
  - 短上下文单流最高 `658–778 tok/s`；95K 长上下文实测 `534–599 tok/s`；225K 长上下文 `435 tok/s`。
  - 重复代码改写场景较同并发常规生成提速 `+88%`；同前缀热缓存命中率 `94%–98%`。
  - Tool Calling / Vision / 1M 上下文全通。
- **多后端与硬件自动兜底**：
  - 主力：`Infernix`（Blackwell G4 `sm_120a` NVFP4 + DFlash2 + Vision）。
  - 备选/兜底：`SGLang`（H100 FP8 / G4 NVFP4）、`llama.cpp`（A100 Q8_0）、双模式共存（`8080` + `18080`）。
- **Google Drive / HuggingFace 极速拉取**：
  - 自动检测本机 `rclone.conf`，优先从 Google Drive 内网直拉预转换 `.infernix` / `.ngram` 与预编译包（缺则自动回退 HF 私有仓或源仓自动转换），部署结束自动销毁云端临时凭据。
- **ColabControl 桌面控制台（原生 WinForms / .NET 4.x 零额外依赖）**：
  - 实时吞吐折线图、真实缓存命中率、Infernix `/slots` 实时上下文监测与 ≥100K `/compact` 提醒。
  - **智能双端隧道联动（`Auto` / `Relay` / `Local`）**：默认 `Auto` 模式下电脑在线优先切回本机直连（自动通知中转服务器释放隧道防互踢、自动接管 `[?]` 孤儿 GPU、同步监听 `8080` / `18080` 双端口），本机不可用则自动兜底桥接服务器；并支持「交接隧道给服务器保活（关电脑防回收）」、指挥服务器一键抢卡、联动收工停卡及 OAuth 续期同步。
  - 一键开机部署、静默无窗隧道/桥接、切换后端、Google Drive 同步/状态/OAuth 续期、收工停卡防扣点。

---

## 目录结构

```text
Google-g4/
├── build.ps1                          # 一键编译脚本（调用系统 .NET 4.x csc.exe）
├── assets/                            # 应用图标与高 DPI 清单
├── src/                               # ColabControl 桌面控制台 C# 源码
├── configs/
│   ├── opencode.example.json          # OpenCode 脱敏配置模板（含 Compaction 55% + Vision）
│   └── AGENTS.example.md              # 工作区指令示例
├── linux-relay/                       # Linux VPS / 飞牛 NAS 中转一键抢机 + 桥接模块
│   ├── colab_relay.py                 # 零依赖服务端控制器（start/tunnel/status/stop/web）
│   ├── tg_bot.py                      # 零依赖 Telegram 机器人（手机一键抢卡/进度推送/停卡）
│   ├── client-bridge.ps1              # Windows 电脑端一键自愈桥接脚本（8080 + 18080 + 8787）
│   ├── systemd/                       # systemd 持久化服务模板（tunnel / web / tgbot）
│   └── README.md                      # 服务器部署、电报遥控与 SSH/Tailscale 桥接教程
└── colab-tools/
    ├── colab-env.ps1                  # 公共辅助库（清代理防 403、重试、单实例隧道管理）
    ├── start-colab-cyberfrost-infernix.ps1  # 主力 G4 Infernix 一键部署脚本
    ├── remote_deploy_cyberfrost_infernix.py # 云端部署/转换/启动器
    ├── start-colab-cyberfrost-fast.ps1      # SGLang 备选部署脚本
    ├── remote_deploy_cyberfrost_sglang.py   # SGLang 云端部署器
    ├── start-colab-llm.ps1 / remote_deploy_llama.py    # llama.cpp 回退部署
    ├── start-colab-modeb.ps1 / remote_deploy_infernix.py # 双模式副通道
    ├── switch-colab-mode.ps1          # 云端热切换推理后端（不销毁实例）
    ├── tunnel-colab-llm.ps1           # 自愈双端口 SSH 隧道（8080 / 18080）
    ├── launch-tunnel-silent.vbs       # 控制台调用的无窗静默隧道入口
    ├── 启动隧道.cmd                    # 双击独立终端启动隧道入口
    ├── check-colab-health.ps1         # 一键只读健康巡检（云端+隧道+槽位）
    ├── watch-colab-speed.ps1          # 实时吞吐与上下文掉速监控
    ├── test-colab-llm.ps1             # 8080/18080 端到端真机测速
    ├── sync-models-to-gdrive.ps1      # Google Drive 加速仓状态/增量同步/OAuth 续期
    ├── push-cyberfrost-hf.ps1         # 推送已转换产物到私有 HF 仓
    ├── stop-colab-llm.ps1             # 收工停卡（停隧道并销毁全部云端实例）
    └── cache/                         # 放置从 Release 下载的预编译缓存包及 .sha256
```

---

## Release 预编译软件产物（v1.0.0）

大体积预编译包与免编译控制台程序随 **[GitHub Releases](../../releases)** 分发：

| 产物文件 | 大小 | 放置位置 | 用途 |
| :--- | :--- | :--- | :--- |
| `ColabControl.exe` | ~184 KB | `dist/ColabControl.exe` | 免编译直接运行的 Windows 算力控制台（含电脑优先直连与 24h 保活交接） |
| `infernix-serve-sm120a.tar.gz` | ~354 MB | `colab-tools/cache/` | Blackwell (`sm_120a`) 预编译 Infernix 引擎，省去每次 ~8 分钟云端编译 |
| `flashinfer-sm120a-cache.tar.gz` | ~28 MB | `colab-tools/cache/` | SGLang Blackwell FlashInfer 算子缓存包 |
| `*.sha256` | <1 KB | 对应同目录 | 完整性校验文件 |

下载后请用 PowerShell 核对 SHA256（与仓内 `colab-tools/cache/*.sha256` 一致）：

```powershell
Get-FileHash .\colab-tools\cache\infernix-serve-sm120a.tar.gz -Algorithm SHA256
Get-FileHash .\colab-tools\cache\flashinfer-sm120a-cache.tar.gz -Algorithm SHA256
```

---

## 快速上手

### 1. 本机前置依赖（Windows 10/11）
1. **Google Colab 付费算力账号**：需具备可用计算单元（CU），可分配 G4（RTX PRO 6000 96GB）/ H100 / A100。
2. **安装并登录 `google-colab-cli`**（强烈推荐使用 `uv`，兼容自动孤儿实例接管；脚本与控制台也会自动回退从 `PATH` 查找 `colab.exe`）：
   ```powershell
   # 如尚未安装 uv：irm https://astral.sh/uv/install.ps1 | iex
   uv tool install google-colab-cli
   colab login
   ```
3. **生成 OpenSSH 密钥**（如 `%USERPROFILE%\.ssh\id_ed25519` 尚不存在，供 `colab ssh` 隧道认证）：
   ```powershell
   ssh-keygen -t ed25519 -f "$env:USERPROFILE\.ssh\id_ed25519"
   ```
4. **下载 Release 预编译包**（强烈推荐）：从 [GitHub Releases](../../releases) 下载 `infernix-serve-sm120a.tar.gz` 放入 `colab-tools\cache\`（否则每次新开 G4 云端会多花 ~8 分钟编译引擎）。
5. **网络与代理环境说明（关键）**：
   - 脚本默认会清理 `HTTP_PROXY` / `HTTPS_PROXY` 并设 `NO_PROXY=*`（适用于**软路由透明代理**或 **Clash/v2rayN 开启 TUN 虚拟网卡模式**，可避免本地代理端口拦截 `colab.exe` 返回 `403`）。
   - 若本机**无软路由且未开 TUN**（仅使用本地系统代理），请先在代理软件中开启 **TUN 模式**，或在命令行显式传入 `-Proxy http://127.0.0.1:<端口>`。

### 2. 配置 OpenCode
将 `configs/opencode.example.json` 复制到 `%USERPROFILE%\.config\opencode\opencode.json`（按需调整模型与权限；可通过环境变量 `OPENCODE_WORKSPACE` 自定义控制台拉起 OpenCode 的默认工作区目录）。

### 3. 编译或运行桌面控制台
- **直接使用**：从 Release 下载 `ColabControl.exe` 放入本目录 `dist\ColabControl.exe` 双击运行。
- **源码自编译**（无需 Visual Studio，直接调用 Windows 自带 .NET Framework 4.x `csc.exe`）：
  ```powershell
  powershell -NoProfile -ExecutionPolicy Bypass -File .\build.ps1
  ```

### 4. 首次开机与加速仓复刻（3 步达到 2 分钟秒开）
1. **首次启动（自动转换权重，约 5–10 分钟）**：打开 `ColabControl.exe`，选择 `Infernix 极速单跑 (Cyber-Frost NVFP4)` + `G4` 并一键部署；脚本会自动从公开仓 `Blackfrost-AI/Cyber-Frost-35B-NVFP4` 拉取原权重并完成 Infernix 转换与上线。
2. **转存自己的加速仓（二选一，不中断推理）**：
   - **Google Drive 方案（推荐）**：安装 [rclone](https://rclone.org/) 至 `%USERPROFILE%\.local\bin\rclone.exe`，运行 `rclone config` 创建名为 `gdrive` 的远程至 `%USERPROFILE%\.config\rclone\rclone.conf`，随后在控制台点击 **「更多工具 ▾ → 增量同步云端模型到 Google Drive...」**。
   - **私有 HuggingFace 方案**：在控制台点击 **「更多工具 ▾ → 配置 Cyber-Frost 加速仓 (HF 私有仓)...」** 填入你的仓库 ID 与带写权限的 `HF_TOKEN`，再点 **「推送云端转换产物到私有 HF 仓...」**。
3. **第二次起极速秒开**：后续每次新开 G4 显卡都会优先从你的 Google Drive（`gdrive:Colab-Models`）或私有 HF 仓直拉已转换产物，免去下载与转换，约 **2 分钟**直接满血上线。

### 4. 常用命令行入口
```powershell
# 一键健康巡检（云端显存/内存/余额 + 本地隧道 + 活跃槽位）
.\colab-tools\check-colab-health.ps1

# 实时吐字速度与上下文监控（单次）
.\colab-tools\watch-colab-speed.ps1 -Once

# 在线原机热切换为满血 6M KV Infernix（不销毁 VM）
.\colab-tools\start-colab-cyberfrost-infernix.ps1 -SkipAllocate -SkipTunnel -SkipTest

# 查看 Google Drive 加速仓目录占用 / 刷新 OAuth 授权
.\colab-tools\sync-models-to-gdrive.ps1 -StatusOnly
.\colab-tools\sync-models-to-gdrive.ps1 -Reauth

# 收工停卡防扣点（停止本地隧道并销毁云端实例）
.\colab-tools\stop-colab-llm.ps1
```

---

## 服务器中转一键抢机与电脑桥接（Linux VPS / 飞牛 NAS）

如果你有一台海外 Linux VPS（推荐美东/欧洲节点）或常驻 NAS，可将抢机、部署与 Colab 隧道托管在服务器上，再通过 SSH 加密转发或 Tailscale 内网安全桥接到你的电脑（多台设备共享、免本地代理折腾、极少断流）：

- 服务端控制与网页控制台：`linux-relay/colab_relay.py`（零第三方依赖，支持 `G4→Infernix` / `H100→SGLang` / `A100→llama.cpp` 阶梯抢卡自动分派）
- 手机电报一键抢卡机器人：`linux-relay/tg_bot.py`（Long Polling 零端口暴露 + Chat ID 白名单 + HTML 进度条卡片与原地刷新 + 24h 保活接管/释放隧道 + 60 分钟闲置提醒/6h 延后 + 停卡二次确认）
- Windows 电脑端一键桥接：`linux-relay/client-bridge.ps1`（支持 `8080` + `18080` + `8787` 双端口映射，并自动遵循 `~/.ssh/config` 端口）
- 桌面控制台零命令联动：在 `ColabControl.exe` 中点击 **「更多工具 ▾ → 配置中转服务器与隧道模式...」** 填入 SSH 别名（如 `vps1`，模式默认 `Auto`）；出门手机抢卡由服务器 24h 保活防回收，回到电脑点 **「静默启动 / 重连隧道」** 自动释放服务器隧道并优先切回本机直连（关电脑前点「交接隧道给服务器保活」即可无缝交还服务器）
- 完整搭建与 `systemd` 教程见 **[linux-relay/README.md](linux-relay/README.md)**

---

## 安全与防坑说明

1. **严格仅本机监听**：所有云端推理端口均强制绑定 `127.0.0.1`（`18081` / `18080`），不暴露公网端口，仅通过加密 SSH 隧道映射至本机 `127.0.0.1:8080` / `18080`。
2. **本地代理冲突自动清理**：脚本内置 `Initialize-ColabProxyEnv`，调用 `colab.exe` / 本地 `127.0.0.1` 时自动清理代理环境变量并设 `NO_PROXY=*`，避免被本机 HTTP 代理拦截返回 403。
3. **凭据零残留**：`rclone.conf` 与 `HF_TOKEN` 等敏感信息均不写入仓库；云端部署时动态上传至 `/tmp/.rclone_deploy.conf`（`0600`）并在 `finally` 中自动销毁。
4. **PowerShell 5.1 编码约定**：含中文 `.ps1` 保持 UTF-8 with BOM；`.py` 保持 UTF-8 without BOM + LF。
