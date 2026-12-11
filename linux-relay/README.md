# Linux 服务器中转与桥接指南（一键抢机 → 桥接本地电脑）

本目录提供一套**零第三方 Python 依赖**的 Linux 服务端控制器（适用美东/欧洲 VPS、Ubuntu/Debian 服务器或飞牛 fnOS NAS），用于：
1. 在海外/常驻服务器上**一键抢占 Colab GPU 并按实际显卡自动分派部署脚本**（`G4 → Infernix 满血 6M KV`、`H100 → SGLang`、`A100 → llama.cpp`，100% 复用仓库内 `colab-tools/` 脚本）；
2. 由服务器后台常驻维持自愈 Colab SSH 隧道（海外 VPS 紧邻 Colab 机房，比家宽直连更稳、零本地代理冲突）；
3. 通过 **SSH 加密转发** 或 **Tailscale / WireGuard 私人内网** 安全桥接到你的一台或多台本地电脑，本地 OpenCode 无需改配置继续直连 `http://127.0.0.1:8080/v1`。

---

## 桥接架构

```text
你的 Windows/macOS 电脑 (OpenCode -> http://127.0.0.1:8080/v1)
   ▲  桥接二选一：
   │  A. 在 ColabControl.exe 配置中转别名点击「静默启动 / 重连隧道」（或运行 client-bridge.ps1 映射 8080 + 18080 + 8787）
   │  B. Tailscale / WireGuard 私人内网直连（连本地转发命令都省）
   ▼
Linux 中转服务器 (VPS / 飞牛 NAS)
   - colab_relay.py start / stop / status / tunnel / web
   - systemd 常驻保活隧道与轻量 Web 控制台（默认严格仅绑 127.0.0.1）
   ▼
Google Colab G4 (RTX PRO 6000 96GB, 仅监听 127.0.0.1:18081)
```

---

## 一、服务器端初始化（只需做一次）

```bash
# 1. 安装 uv 与 google-colab-cli 并登录你的 Google Colab 账号
curl -LsSf https://astral.sh/uv/install.sh | sh
export PATH="$HOME/.local/bin:$PATH"
uv tool install google-colab-cli
colab login

# 2. 生成 SSH 密钥（供 colab ssh 隧道认证）
[ -f ~/.ssh/id_ed25519 ] || ssh-keygen -t ed25519 -N "" -f ~/.ssh/id_ed25519

# 3. 克隆仓库并放入 Release 预编译包（可选但强烈推荐，省每次 ~8 分钟编译）
git clone https://github.com/KAIUC/Google-g4.git /opt/Google-g4
cd /opt/Google-g4
# 可从 GitHub Release v1.0.0 下载 infernix-serve-sm120a.tar.gz 放入 colab-tools/cache/
# 如需 Google Drive 2 分钟极速拉取，将你的 rclone.conf 放到 ~/.config/rclone/rclone.conf (chmod 600)
```

---

## 二、常用命令（一键抢机 / 查状态 / 停卡）

```bash
cd /opt/Google-g4

# 1. 一键抢 G4 + 部署满血 6M KV Infernix + 后台拉起 127.0.0.1:8080 隧道
python3 linux-relay/colab_relay.py start --gpu G4

# 支持智能阶梯抢卡（G4 4轮 -> H100 -> A100）
python3 linux-relay/colab_relay.py start --gpu auto

# 仅在已有实例原地重拉部署（绝不新抢卡）
python3 linux-relay/colab_relay.py start --skip-allocate

# 2. 查看云端显存/余额/KV 池与本地隧道健康状态
python3 linux-relay/colab_relay.py status

# 3. 启动轻量浏览器控制面板（默认仅监听 127.0.0.1:8787，配合桥接访问）
python3 linux-relay/colab_relay.py web

# 4. 收工停卡防扣点（停止隧道并销毁云端全部 Colab 实例）
python3 linux-relay/colab_relay.py stop

# 5. 一键打印供本地电脑复制的桥接命令
python3 linux-relay/colab_relay.py bridge-cmd --server-hint user@your-vps-ip
```

---

## 三、桥接到你的本地电脑

### 方式 A：桌面控制台自动联动 / Windows 一键自愈桥接（最安全，服务器不暴露任何额外端口）
1. 在服务器上启用轻量 Web 面板（或配好 `systemd/colab-relay-web.service`）：
   ```bash
   python3 linux-relay/colab_relay.py web --web-bind 127.0.0.1 --web-port 8787
   ```
2. **推荐（桌面控制台零命令双向联动）**：
   - 在本机 `%USERPROFILE%\.ssh\config` 配置服务器免密别名（如 `Host vps1`）；
   - 打开 `ColabControl.exe`，点击 **「更多工具 ▾ → 配置中转服务器与隧道模式...」** 填入别名并保持 **`Auto`（优先电脑直连）**；
   - 手机在 Telegram 抢卡成功后，服务器自动拉通 24h 保活隧道防空闲回收；回到电脑点 **「静默启动 / 重连隧道」** 会**自动调 `/api/stop-tunnel` 释放服务器隧道并优先切回本机直连**（本机断连则自动兜底桥接 `8080` / `18080` / `8787`）；
   - 关电脑前想继续保住实例不被回收，点控制台 **「更多工具 ▾ → 交接隧道给服务器保活」** 或在手机点 **「🔌 接管隧道(保活)」** 即可无缝转交服务器 24h 占卡。
3. **命令行方式（无需启动桌面控制台）**：
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\linux-relay\client-bridge.ps1 -Server "user@your-vps-ip" -OpenWeb
   ```
   - `client-bridge.ps1` 默认同时转发 `8080` + `18080` + `8787`，且 `-SshPort` 默认为 `0`（自动沿用 `~/.ssh/config` 端口，未配置时默认 `22`）。
4. 浏览器打开 `http://127.0.0.1:8787`（或在手机 Telegram）点 **「一键抢机 + 部署 + 开隧道」**，就绪后你电脑的 OpenCode 直接连 `http://127.0.0.1:8080/v1` 即可，配置一行不用改！

### 方式 B：Tailscale / WireGuard 私人内网直连（免跑本地转发）
1. 服务器端隧道与 Web 面板显式绑定 Tailscale 内网 IP（**绑定非环回地址时必须设置 `--token`**）：
   ```bash
   python3 linux-relay/colab_relay.py web \
     --web-bind 100.x.y.z --web-port 8787 --token "替换成高强度随机密钥" \
     --bind 100.x.y.z --local-port 8080
   ```
2. 电脑端 `opencode.json` 将 `baseURL` 改为 `http://100.x.y.z:8080/v1`；手机或电脑浏览器打开 `http://100.x.y.z:8787` 填入 Token 即可随时一键抢机或停卡。

---

## 四、Telegram 电报机器人手机一键抢卡（免开公网端口 · 强烈推荐）

`linux-relay/tg_bot.py` 采用 **Long Polling 主动出站轮询**，服务器**无需开放任何公网端口、无需域名、手机也不用开 Tailscale**，即可在 Telegram 聊天窗一键抢 G4、实时收进度推送、查显存/余额与收工停卡。

### 1. 准备 Bot Token 与个人 Chat ID
1. 在 Telegram 找 `@BotFather` 发送 `/newbot`，按提示起名拿到 `TG_BOT_TOKEN`。
2. 在 Telegram 找 `@userinfobot` 发送任意消息，拿到你自己的纯数字 `Id`（作为 `TG_ALLOWED_CHAT_IDS` 白名单；**机器人强制开启白名单校验，只响应你本人，其他任何人消息一律忽略**）。

### 2. 前台快速启动测试
```bash
cd /opt/Google-g4
export TG_BOT_TOKEN="你的BotToken"
export TG_ALLOWED_CHAT_IDS="你的数字ChatID"
# 若本地 NAS 需走代理连 Telegram API，可追加: export TG_PROXY="http://127.0.0.1:7890"
python3 linux-relay/tg_bot.py --bind 127.0.0.1 --local-port 8080
```
启动后在手机给机器人发送 `/menu` 即可弹出 HTML 富文本算力卡片与动态内联按钮（`🚀 抢 G4 满血` / `⚡ 阶梯兜底` / `📊 刷新状态` / `🔌 接管隧道(保活)` ↔ `🔓 释放隧道(让电脑)` / `📜 运行日志` / `🛑 收工停卡` / `💻 电脑怎么连？`，支持原地刷新不刷屏与北京时间显示）。机器人同时内置**云端长时闲置防烧钱提醒**（默认 `TG_IDLE_WARN_MINS=60`，支持「立即停卡 / 延后 6h 继续保活 / 延后 1h」按钮，设为 `0` 关闭，绝不擅自自动停卡）。

### 3. `systemd` 后台开机常驻（推荐）
```bash
sudo tee /etc/google-g4-tgbot.env >/dev/null <<'EOF'
TG_BOT_TOKEN=你的BotToken
TG_ALLOWED_CHAT_IDS=你的数字ChatID
EOF
sudo chmod 600 /etc/google-g4-tgbot.env

sudo cp /opt/Google-g4/linux-relay/systemd/colab-relay-tgbot.service /etc/systemd/system/
# 编辑其中的 User= 与 WorkingDirectory=（若电脑端走 Tailscale 直连，将 --bind 改为 100.x.y.z）
sudo systemctl daemon-reload
sudo systemctl enable --now colab-relay-tgbot
```

---

## 五、`systemd` Web 控制台常驻托管（可选）

```bash
sudo cp /opt/Google-g4/linux-relay/systemd/colab-relay-web.service /etc/systemd/system/
# 编辑其中的 User= 与 WorkingDirectory= 后启用
sudo systemctl daemon-reload
sudo systemctl enable --now colab-relay-web
```

---

## 安全红线

- **严禁将 `8080` 或 `8787` 绑定 `0.0.0.0` 直接暴露公网**（程序默认直接拒绝非内网地址绑定；非环回地址运行 Web 控制台强制校验 Bearer Token），避免公网扫描刷光 Colab 计算单元。
- 若 CLI 偶发 503 需要网页端兜底抢卡：在自己电脑浏览器打开 Colab 连上 G4 后，在服务器执行 `python3 linux-relay/colab_relay.py start` 即可自动探测并 `ADOPT` 接管 `[?]` 显卡实例。
