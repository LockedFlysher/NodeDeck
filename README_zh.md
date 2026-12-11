# NodeDeck

<p align="center">
  <img src="docs/icon.png" alt="NodeDeck icon" width="128" />
</p>

<p align="center">
  <a href="README.md"><strong>English</strong></a> ·
  <a href="https://lockedflysher.github.io/NodeDeck/"><strong>项目主页 (Pages)</strong></a> ·
  <a href="#朋友联机开黑神器">朋友联机开黑</a> ·
  <a href="#核心特性">核心特性</a> ·
  <a href="#安装与升级">安装与升级</a>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Version-v3.2.0-0ea5e9?style=flat-square" alt="v3.2.0" />
  <img src="https://img.shields.io/badge/Platforms-macOS%20%7C%20Windows%20%7C%20Linux%20%7C%20iOS%20%7C%20Android-1f6f78?style=flat-square" alt="All 5 Platforms" />
  <img src="https://img.shields.io/badge/P2P%20Mesh-EasyTier%20UDP%20直连-2d6a4f?style=flat-square" alt="P2P Mesh" />
  <img src="https://img.shields.io/badge/License-MIT%20%2B%20GPL--3.0-4a5568?style=flat-square" alt="License" />
</p>

> [!IMPORTANT]
> **全新版本 `v3.2.0` 发布 — 全链路安全架构重构与加固，强烈推荐所有用户升级！**
> - **本地 UI API 防护（Tailscale LocalAPI + Syncthing CSRF 范式）**：Windows / Linux 桌面端每次启动生成独立 CSPRNG `X-NodeDeck-UI-Token` 令牌，严格校验 `Host` 与 `Origin/Referer` 并附带 `X-Frame-Options: DENY`，彻底阻断 DNS Rebinding 与跨站请求伪造。
> - **严格加密网段边界与敏感凭据保护（TCP 48025 & UDP 28445）**：文件与剪贴板代理 `TCP 48025` 收紧为仅接受个人加密网格（`10.99.0.0/16`）与回环流量，禁止远程读取/篡改凭据文件与 SSH 私钥（返回 `403`）；联机语音 `UDP 28445` 逐包强校验 `10.100.0.0/16` 房间成员源 IP。
> - **控制面令牌落盘哈希、OS CSPRNG、属主级权限与零重启即时吊销**：服务端数据库仅存 SHA-256 哈希后的会话/访客令牌（兼容平滑升级），仅信任本机反代 `X-Real-IP`；跨端统一 `getrandom` 真随机与属主级文件权限（`0600` / Windows `icacls`）；改密与吊销设备通过 Sunshine Live Web API 零重启瞬间踢出。

**NodeDeck** 是一款原生覆盖 **macOS / Windows / Linux / iOS & iPadOS / Android** 全五端的私有 P2P 组网、硬件加速远程桌面与跨端设备工作台。

它既能让**朋友之间免云服务器、免公网 IP 直接组建低延迟虚拟局域网开黑联机（MC、僵尸毁灭工程等）**，又能以 4K/120Hz 低延迟串流你的主力电脑、实验室 GPU 工作站与服务器，配合无感剪贴板同步、零 SSH 文件互传、息屏唤醒与远程 WoL 开机，一套软件全部搞定。

---

## 🎮 朋友联机开黑神器（一大核心亮点）

厌倦了为玩联机游戏每月租昂贵的云服务器、折腾公网 IP、配置路由器端口转发，或是忍受公共联机平台的高延迟与限速？

NodeDeck 内置纯 Rust 驱动的 **EasyTier 全互联 P2P 虚拟局域网**：
- **免云服务器 · 免公网 IP · 免端口映射**：你和朋友各自安装 NodeDeck 并登录同一私有组网后，每台电脑自动获得固定的虚拟局域网 IP（如 `10.99.0.x`），跨网自动完成 **UDP NAT 打洞 P2P 直连**，延迟几乎等同局域网。
- **天然适配所有局域网 / 自建服联机游戏**：
  - **Minecraft（我的世界 / 大型整合包）**：房主单人存档直接点「对局域网开放」或本机开服，好友输入 `10.99.0.x:端口` 即可直连满速开黑。
  - **僵尸毁灭工程（Project Zomboid）**：房主游戏内直接点「主机（Host）」开房，朋友填房主虚拟 IP + `16261` 端口即刻进服，模组自动同步不卡顿。
  - **泰拉瑞亚（Terraria）、幻兽帕鲁（Palworld）、星露谷物语（Stardew Valley）、饥荒联机版、文明 / 群星 / 红警** 等任何支持局域网或 IP 直连的游戏开箱即用。
- **低配电脑 / iPad 也能一起玩 3A 与大型整合包**：如果朋友手头只有轻薄本或平板，直接通过 NodeDeck 内置的 **4K/120Hz 硬件加速远程桌面**（支持相对鼠标锁定）远控你的高配主机就能流畅同玩！

---

## 核心特性

- **全五端原生覆盖（macOS · Windows · Linux · iOS/iPadOS · Android）**
  - **macOS**：SwiftUI + 原生 VideoToolbox 硬解 + 内置无头被控端 `nodedeck-host`。
  - **Windows**：原生 Rust + D3D11/SDL2 串流 + **0 MB 显存 / 6 MB 内存** 轻量托盘驻留（窗口关闭到托盘立即销毁 WebView2，绝不抢占游戏/AI 显存）。
  - **Linux**：原生 Rust + FFmpeg VAAPI/NVDEC + SDL2 + 多用户 `:99` 独立虚拟桌面隔离。
  - **iOS / iPadOS & Android**：内置无 TUN 组网、延迟优先自动降画质防卡死、键盘弹出画面自动居中直输。
- **五端真正无感双向剪贴板同步**
  - 彻底告别手动“发送/拉取”按钮：优先通过加密 Mesh 通道（`TCP 48025` `/peer/v1/clipboard`）实现 **<20ms 毫秒级无感双向同步**（`?since=<hash>` 零带宽校验，自动回退加固 SSH），窗口失焦同样实时同步。
- **全显卡 64 位真实显存与实时 GPU 监控**
  - Linux 与 Windows 现均支持 **NVIDIA（`nvidia-smi`）+ AMD / Intel（64 位注册表 `qwMemorySize` + 原生 WDDM 实时性能计数器）**，彻底消除旧版 Windows 4095 MB 溢出与虚拟显示器误报。
- **零 SSH 跨端文件互传**
  - 五端间直接通过 P2P Mesh 通道高速传输大文件与游戏整合包，支持进度条、冲突重命名/跳过/覆盖与一键取消。
- **全三端息屏唤醒 & 五端 WoL 远程开机**
  - 连接时自动唤醒 Windows / macOS / Linux 熄屏并在串流期间阻止系统休眠；支持五端一键发送 Wake-on-LAN 魔术包唤醒局域网离线主机。
- **一键自动更新 & 开发者运维套件**
  - 内置 GitHub Release SHA-256 校验一键更新；同时提供 SSH 终端、`-L/-R/-D` 端口转发、VS Code Remote-SSH 工作区发现与 macOS 访达目录挂载。

---

## 安装与升级

前往 [GitHub Releases 最新版（v3.2.0）](https://github.com/LockedFlysher/NodeDeck/releases/latest) 下载对应平台安装包（均附 `SHA256SUMS.txt` 校验）：

| 平台 | 安装包 | 说明 |
| --- | --- | --- |
| **macOS** (Apple Silicon, 14+) | `NodeDeck-macos-arm64-v3.2.0.zip` | 解压拖入 `/Applications`，首次打开若拦截可执行 `xattr -dr com.apple.quarantine "/Applications/NodeDeck.app"` |
| **Windows** (10/11 x64) | `NodeDeck-windows-x86_64-v3.2.0.msi` | 双击一键安装，含零显存托盘主程序 + 守护进程 + 被控端 |
| **Linux** (Ubuntu / Debian x64) | `nodedeck_3.2.0_amd64.deb` | `sudo apt install ./nodedeck_3.2.0_amd64.deb` |
| **iOS / iPadOS** (17+) | `NodeDeck-ios-arm64-v3.2.0.ipa` | AltStore / SideStore / TrollStore 侧载安装 |
| **Android** (9+ arm64) | `NodeDeck-android-arm64-v3.2.0.apk` | 直接安装即可 |

---

## 从源码构建

```bash
git clone --recursive https://github.com/LockedFlysher/NodeDeck.git
cd NodeDeck
```

- **macOS**：`swift test && INSTALL=1 zsh scripts/build-app.sh release`
- **Windows / Linux (Rust)**：`cargo test --manifest-path crates/nodedeck-win/Cargo.toml` / `BUNDLE_HOST=1 ./linux/build-deb.sh`
- **Android**：`cd android && ./gradlew testDebugUnitTest assembleRelease`
- **iOS**：`xcodebuild -project ios/NodeDeckiOS.xcodeproj -scheme NodeDeck -configuration Release -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build`

---

## 开源协议与第三方声明

- NodeDeck 一方 Swift / Rust / Kotlin 代码采用 **MIT 协议**（详见 [LICENSE](LICENSE)）。
- 内置串流协议层 `moonlight-common-c`（**GPL-3.0**）与源码编译内置的无头宿主机服务 `Sunshine`（`third_party/sunshine` → `nodedeck-host`，**GPL-3.0**）详见 [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md)。
