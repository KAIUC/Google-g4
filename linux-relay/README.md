# Linux 服务器中转与桥接指南（一键抢机 → 桥接本地电脑）

本目录提供一套**零第三方 Python 依赖**的 Linux 服务端控制器（适用美东/欧洲 VPS、Ubuntu/Debian 服务器或飞牛 fnOS NAS），用于：
1. 在海外/常驻服务器上**一键抢占 Colab G4 显卡并自动部署满血 6M KV Infernix**（100% 复用仓库内 `colab-tools/remote_deploy_cyberfrost_infernix.py`）；
2. 由服务器后台常驻维持自愈 Colab SSH 隧道（海外 VPS 紧邻 Colab 机房，比家宽直连更稳、零本地代理冲突）；
3. 通过 **SSH 加密转发** 或 **Tailscale / WireGuard 私人内网** 安全桥接到你的一台或多台本地电脑，本地 OpenCode 无需改配置继续直连 `http://127.0.0.1:8080/v1`。

---

## 桥接架构

```text
你的 Windows/macOS 电脑 (OpenCode -> http://127.0.0.1:8080/v1)
   ▲  桥接二选一：
   │  A. 运行 client-bridge.ps1（SSH 一键同时映射 8080 推理 + 8787 网页控制台）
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

### 方式 A：Windows 一键自愈桥接（最安全，服务器不暴露任何额外端口）
1. 在服务器上启用轻量 Web 面板（或配好 `systemd/colab-relay-web.service`）：
   ```bash
   python3 linux-relay/colab_relay.py web --web-bind 127.0.0.1 --web-port 8787
   ```
2. 在你的 Windows 电脑运行（加 `-OpenWeb` 可自动弹出网页控制台点“一键抢机”）：
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\linux-relay\client-bridge.ps1 -Server "user@your-vps-ip" -OpenWeb
   ```
3. 浏览器打开 `http://127.0.0.1:8787` 点 **「一键抢机 + 部署 + 开隧道」**，就绪后你电脑的 OpenCode 直接连 `http://127.0.0.1:8080/v1` 即可，配置一行不用改！

### 方式 B：Tailscale / WireGuard 私人内网直连（免跑本地转发）
1. 服务器端隧道与 Web 面板显式绑定 Tailscale 内网 IP（**绑定非环回地址时必须设置 `--token`**）：
   ```bash
   python3 linux-relay/colab_relay.py web \
     --web-bind 100.x.y.z --web-port 8787 --token "替换成高强度随机密钥" \
     --bind 100.x.y.z --local-port 8080
   ```
2. 电脑端 `opencode.json` 将 `baseURL` 改为 `http://100.x.y.z:8080/v1`；手机或电脑浏览器打开 `http://100.x.y.z:8787` 填入 Token 即可随时一键抢机或停卡。

---

## 四、`systemd` 开机常驻托管（可选）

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
