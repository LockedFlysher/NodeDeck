# NodeDeck 项目宪法（Project Constitution）

> **生效日期**：2026-12-01  
> **适用范围**：NodeDeck 仓库内全部端侧客户端、被控端宿主机服务、组网守护进程、自托管控制面、Rust 共享内核、构建脚本与文档。  
> **最高基准**：**macOS 版本（`Sources/NodeDeck` + `Sources/NodeDeckCore`）是本项目的黄金标杆与最强参考实现**；所有跨平台实现、功能补齐与 v3.0 演进必须以 macOS 版的能力深度、稳定性与交互品质为准绳。

---

## 序言：项目定位

**NodeDeck** 是面向 GPU 工作站、实验室服务器、组网节点与 HPC 集群的**本地优先、全栈自托管**跨平台运维与超低延迟远程桌面工作台。

它把 **OpenSSH 主机管理、实时 CPU/GPU/Slurm/进程监控、EasyTier 自动 P2P 组网、内置硬件加速远程桌面（Moonlight/Sunshine 协议）、SSH 端口转发、终端与文件访问、以及无头被控端编排** 融合进同一款轻量、无广告、零遥测的原生产品中。

---

## 第一条：最高原则与不可逾越的红线

### 1.1 macOS 黄金标杆原则（Mac-First Reference Parity）
- **macOS 版是当前最好用、功能最完整的参考旗舰**。新增能力优先在 macOS 验证打磨，或在核心层设计时同步确保 macOS 体验不受折损。
- 其他平台（Linux / Android / iOS / 未来 Windows 与 v3 Flutter）在实现任何模块时，**必须对照 macOS 逐项审计，禁止擅自删减核心能力**（例如远端编码器与采集配置、实时链路质量徽章、悬浮性能监测球、双向剪贴板、隐私屏、Slurm/多卡 GPU/进程监控等）。
- 仅允许因**操作系统硬约束**存在明确边界差异（例如 iOS 仅作主控端、无本地 Finder 挂载与本地 VS Code 进程），且所有边界必须在第二条中明文登记。

### 1.2 产品级交互与文案原则
- **界面只服务于最终用户**：严禁在 UI 中出现面向开发者的解释文字、括号式“我做了什么”的补丁说明、内部代号或调试口吻。
- **免重启、低摩擦**：中英文切换（简体中文 / English / 跟随系统）、编码器与画质调整、SSH 配对与组网重连均应尽量一步直达、无多余弹窗与重复输入（例如 SSH 免 PIN 配对单密码框同时完成认证与提权，严禁让用户输两遍密码）。

### 1.3 本地优先与安全透明原则
- **离线/零云端可用**：不登录账号时仍可完整管理 `~/.ssh/config`、局域网/已有 VPN 主机、SSH 监控与 Moonlight 串流；控制面为可选的自托管能力。
- **零遥测与可审计**：不采集用户行为埋点，全端内置 **「技术原理与安全透明」** 面板，公开本地证书、配置路径与传输协议栈。
- **凭据最小化**：SSH 后台监控优先公钥与免密复用；私钥与敏感密码严禁明文外发第三方。

### 1.4 串流零妥协原则（Zero-Copy & Low-Latency First）
- **原生硬件加速**：严禁使用 WebView 承载 60–165Hz 串流画面；各端必须直连原生硬解与渲染管线（macOS/iOS `VideoToolbox + AVSampleBufferDisplayLayer`、Android `MediaCodec + SurfaceView`、Linux `FFmpeg VAAPI/CUDA + SDL2/Vulkan`）。
- **直连优先于组网，P2P 优先于中继**：局域网直连可达时优先直连；走 EasyTier 组网时强制纯 UDP 监听与延迟优先，实时展示 `LAN / P2P · UDP / Relay` 路径徽章与 RTT。
- **零人为吞吐瓶颈**：任何用户态转发路径（如 iOS 无 TUN 模式）不得因小缓存或逐包拷贝造成丢包或帧堆积。

### 1.5 无损配置与资源洁癖原则
- **绝不破坏用户既有配置**：编辑 `~/.ssh/config` 必须完整保留注释、`Include` 与未知字段；同步远端 Sunshine `host.conf` 必须先探测运行中进程实际使用的配置路径，再做**键值增量合并**，严禁覆写丢失 `pkey`、`cert`、`file_state`、`credentials_file`、`file_apps`。
- **绝不留卡键与僵尸状态**：串流失焦、断开或退出时，必须释放全部修饰键与鼠标按键、自动关闭隐私屏恢复远端显示、清理连接句柄。

---

## 第二条：多端架构角色与明确边界

| 平台 / 子系统 | 源码目录 | 角色定位 | 核心技术栈 | 平台边界与约束 |
| --- | --- | --- | --- | --- |
| **macOS（旗舰标杆）** | `Sources/NodeDeck`, `Sources/NodeDeckCore`, `Sources/CMoonlightCommon` | **全能主控端 + 无头被控端** | SwiftUI + AppKit + VideoToolbox + OpenSSL 3 + Opus + `nodedeck-mesh-daemon` (LaunchDaemon) + `NodeDeckHost.app` | 支持主控、被控、菜单栏常驻、VS Code Remote-SSH、Finder SMB3/`rclone nfsmount`、开机自启 |
| **Linux（工作站 & 宿主机）** | `linux/`, `crates/nodedeck-mesh-daemon` | **全能主控端 + 多用户被控宿主机** | GTK3/Python（待 v3 Phase 2 替换）+ `nodedeck_stream.c` (SDL2 + VAAPI/CUDA) + `nodedeck-host` (`systemd --user`) + Rust Mesh Daemon | 必须兼顾 X11、Wayland (KMS) 与独立虚拟屏 `:99`；通用发布锁 Ubuntu 22.04 (glibc 2.35) |
| **Android（移动主控端）** | `android/` | **移动全功能主控端** | Kotlin + Jetpack Compose + MediaCodec + Opus + `NodeDeckVpnService` (EasyTier JNI TUN) + SSH/VT100/SFTP | 无本地被控端；具备系统级 VPN TUN |
| **iOS / iPadOS（移动主控端）** | `ios/` | **纯主控端（LiveContainer 兼容）** | SwiftUI + UIKit + VideoToolbox + libopus + libssh2 + 魔改零拷贝 EasyTier v2.6.4 静态库 | **严格纯主控端**（无本地被控端）；全静态链接无 VPN 权限依赖，兼容 LiveContainer 侧载 |
| **Control Plane（控制面）** | `server/` | **自托管轻量设备与组网协调服务** | Python (`nodedeck_control.py`, systemd) | 账号会话、设备心跳、证书/SSH 公钥登记、远程唤醒指令、EasyTier Seed/网络下发 |
| **v3 Shared Core（统一内核）** | `crates/nodedeck-core`, `crates/nodedeck-bridge`, `crates/nodedeck-mesh-daemon` | **跨平台单一逻辑真相源** | Rust (`rustls`, `tokio`, `easytier`) | 逐步统一控制面、组网、Sunshine 协议、SSH 解析与码率数学 |

---

## 第三条：已实现功能全景清单（Implemented Capabilities）

### 3.1 主机管理、账号同步与多维监控
- **macOS（标杆）**：
  - 完整解析与无损读写 `~/.ssh/config`（新增、编辑、删除、置顶、搜索、全部/在线/GPU 筛选）。
  - 隔离的 SSH `ControlMaster` 连接复用（`/tmp/ndmux-<uid>/%C`，60s 空闲回收），高速采集：CPU 利用率/型号/核心数、1/5/15m Load、内存与 Swap、磁盘 `/`、Uptime、内核与架构、**多卡 NVIDIA（含功耗 W / 温度 / 显存）**与 **AMD Radeon DRM（含挂起状态）**、**Slurm（`sinfo` 节点汇总与 Idle/Full/Partial/All 筛选）**、**Top 5 CPU 进程（含完整启动参数）**。
  - 三标签页极简详情布局（**概览 / 远程与网络 / 工作区** + 实时计数徽章）、状态栏菜单 Popover 快捷运维、自动刷新间隔控制、开机自启。
  - 控制面账号登录与设备自动同步、远程激活/唤醒主机。
- **Linux / Android / iOS 对齐现状**：
  - 三端均已实现三标签页主机详情、控制面账号同步、多维遥测（含多卡 NVIDIA/AMD、Slurm 筛选、Top 5 进程）、搜索与全部/在线/GPU 筛选、置顶与刷新间隔配置。

### 3.2 EasyTier 自动组网与链路可视化
- **macOS**：内嵌纯 Rust `nodedeck-mesh-daemon`（LaunchDaemon，真 `utun` 零手工点击自动组网），自动扩展 UDP/TCP Seed，强制纯 UDP 监听、禁用 TCP/对称 NAT 打洞与 UPnP 防止海外代理环路；顶部与串流 HUD 实时显示 `P2P · UDP / Relay` 徽章与 RTT，支持「延迟优先 / 画质优先」切换。
- **Linux**：纯 Rust `nodedeck-mesh-daemon`（取代旧 Python agent），支持 `deb postinst` 自动重启、缺失 `easytier-core` 自愈与 `seed_uri` 热重载。
- **Android**：`NodeDeckVpnService` + `libeasytier_android_jni.so` 真 TUN 组网、开机自启与 UDP Seed 变更自动重载。
- **iOS / iPadOS**：进程内 EasyTier v2.6.4 无 TUN 静态库（自动分配每台主机独立探测端口 + 6 端口 Sunshine 串流转发），内置 [patch_easytier.py](ios/EasyTierBridge/patch_easytier.py) 实现 **UDP 零拷贝直通（`udp_fast_rx`）+ 4 MB smoltcp 兜底缓存 + 2 MB 内核 UDP 收发缓存 + `-O3` 编译**，支持局域网直连优先、失败自动切组网隧道。

### 3.3 全栈内置远程桌面（Moonlight / Sunshine）
- **通用协议栈**：全部四端共享 `Sources/CMoonlightCommon`（`RTSP + ENet + FEC + AES-GCM`），支持 `30 / 60 / 120 / 144 / 165 Hz`、`720p / 1080p / 1440p / 4K / Native`、`Auto / HEVC / H.264`、自动码率与中继自适应限流、启动前自动 `/cancel` 清理残留会话、强制绕过系统代理直连 Sunshine API。
- **macOS（标杆）**：VideoToolbox 硬解 + `AVSampleBufferDisplayLayer` + libopus 音频；内置零 Qt6 无头被控端 `NodeDeckHost.app`（`LSUIElement=true` + 录屏/辅助功能权限引导）。
- **Linux**：`nodedeck_stream.c` 原生 SDL2 + FFmpeg VAAPI/CUDA 硬解（带 1:1 悬浮控制球与顶部 HUD）；内置零 Qt6 无头被控端 `/opt/nodedeck/host`（`systemd --user`）。
- **Android**：`MediaCodec` 零拷贝 `SurfaceView` + `OpusAudioPlayer`；支持触控板/直接点击模式、虚拟鼠标键开关与双指手势。
- **iOS / iPadOS**：VideoToolbox + `AVSampleBufferDisplayLayer` + libopus + `AVAudioEngine`（4 缓冲低延迟音频上限 + 防误触发背压 flush）；纯主控端。

### 3.4 串流内交互与操控体系
- **悬浮控制球与 HUD**：macOS / Linux / Android / iOS 全端统一边缘吸附可拖动悬浮球、8 格性能面板（FPS / 码率 / 分辨率 / 编码 / RTT / 路径 / 主机编码耗时 / 渲染状态）、常驻 HUD 开关、快捷分辨率/刷新率切换。
- **双向剪贴板与隐私屏**：SSH 通道自动双向同步剪贴板（兼容 X11 `:0`/`:99`、Wayland 与 macOS `pbcopy/pbpaste`）+ 手动推/拉；隐私屏（Linux DPMS / Windows 关闭显示器）支持启动开启、串流内切换与断开自动恢复。
- **键鼠与触控引擎**：
  - **macOS**：完整 Win32 VK + 扩展键 + 修饰键精确同步 + `⌘↔Ctrl` 映射 + 相对鼠标锁定（`⌃⌥⇧M`）+ 失焦全键释放。
  - **iOS / iPadOS**：
    - 硬件鼠标 / 妙控键盘触控板：独立 `.indirectPointer` 零延迟左/右/中/侧键按下与拖拽、精确对齐真实解码画面的绝对坐标、`UIPointerInteraction` 隐藏视频区内系统灰点双光标、硬件滚轮与双指滚动。
    - 纯触屏：统一多指状态机（触控板模式单指移动/轻点左键/双击/轻点再拖或长按 380ms 拖拽/双指纯右键/双指滚轮；直接点击模式 75ms 右键防误触消抖与双指中点右键）。
    - 键盘：外接硬件键盘自动持有焦点（空 `inputView` 不误弹软键盘）+ `activeModifierVKs` 精确追踪与 `⌘↔Ctrl` 互换；软键盘全量 ASCII 字符经串行队列转标准 Win32 VK 键码，仅非 ASCII 走 UTF-8；**竖屏呼出软键盘时视频平滑上抬，下边缘直接贴合键盘（或快捷键栏）上沿，坐标同步对齐**，顶部提供竖屏一键键盘与快捷键栏按钮；支持 Xbox/PS/MFi 手柄。

### 3.5 SSH 免 PIN 配对、远端编码器与多用户隔离
- **SSH 免 PIN 配对**：本机生成 RSA-2048 证书与 PKCS#12 身份，经 SSH 自动探测远端运行中的 `nodedeck-host`/`sunshine` 进程实际配置文件与 `file_state`，直接注入证书并重启服务，同时保留传统 4 位 PIN 兜底。
- **远端编码器与采集配置（全端核心能力）**：
  - 打开即通过 SSH 读取远端真实 `host.conf`、桌面会话类型（Wayland / X11）、`journalctl` 当前生效编码器或初始化异常、以及 `/dev/dri/renderD*` 渲染节点列表。
  - 完整支持 5 种编码器（`auto / nvenc / vaapi / vulkan / software`）、3 种采集方式（`auto / kms / x11`）、DRM 渲染节点、端口及物理桌面 / 独立虚拟屏（`:99`）多用户隔离模式。
  - 保存时增量合并配置、按需重启并回查 `journalctl` 校验编码器是否真正就绪。

### 3.6 运维工作区与移动运维套件
- **macOS（桌面标杆）**：
  - 一键打开本机终端 SSH 会话（Terminal / iTerm2 等）。
  - 自动发现与直达 **VS Code Remote-SSH** 工作区。
  - 原生 **SMB3 + `rclone nfsmount`** 挂载远端目录到访达（支持自启挂载与协议切换）。
  - SSH `-L / -R / -D`（本地 / 远端 / SOCKS5）端口转发管理（Jupyter / TensorBoard / WebUI 一键浏览器打开）。
- **Android & iOS（移动运维套件）**：
  - 内置交互式 VT100/ANSI SSH 终端（含 `Esc / Tab / Ctrl+C/D/Z/L / 方向键` 快捷栏）。
  - 内置 SFTP 远端文件浏览器（浏览、上传、下载分享、新建目录、删除）。
  - 内置 SSH `-L` 本地端口转发与浏览器直达。
  - SSH 公钥一键复制、自定义 PEM 私钥及口令导入、`~/.ssh/config` 粘贴导入与 `ProxyJump` 支持。

---

## 第四条：关键协议与工程不变量（禁止回退铁律）

以下为本项目实战沉淀的硬性工程约束，任何 PR 或重构**禁止违背**：

1. **Sunshine 配对状态与 mTLS 铁律**：Sunshine 明文 HTTP `/serverinfo`（47989）永远返回 `PairStatus=0`；**仅 HTTPS 互信 `/serverinfo`（47984，TLSv1.2）返回 `PairStatus=1` 或 `401` 才代表真实配对状态**。OpenSSL 3.5 生成 PKCS#12 必须显式指定 `NID_aes_256_cbc`（见 [SunshineCryptoBridge.c](Sources/CMoonlightCommon/src/SunshineCryptoBridge.c)）；macOS 端 mTLS 请求（[SunshineClient.swift](Sources/NodeDeckCore/SunshineClient.swift)）必须强制 TLSv1.2 且直接持盘上 `client.crt`/`client.key` 发起，禁止将私钥导入登录钥匙串导致 `SecurityAgent` 阻塞超时。
2. **Sunshine HTTP / RTSP / EasyTier MTU 铁律**：Sunshine API 请求必须显式禁用系统代理；发起 `/launch` 前若远端 `currentgame != 0` 必须先发 `/cancel` 并轮询等待 `currentgame == 0` 清理残留会话；严禁在空 `sessionUrl0` 时回退到明文 `rtsp://`；经 EasyTier 虚拟网（`10.99.*`，TUN MTU 1360）串流时所有端必须限包 `packetSize = 1024` + `STREAM_CFG_REMOTE` 避免跨 NAT UDP 分片丢包；控制面 `activate_host` 指令状态同时接受 `"done"` 与成功态。
3. **远端服务探测铁律**：禁止盲写死 `~/.config/sunshine/sunshine.conf` 或 `capture = x11`。必须先检查正在运行的 `nodedeck-host`/`sunshine` 进程命令行定位真实 `.conf` 与 `file_state`，对 `systemctl --user` 显式注入 `XDG_RUNTIME_DIR` 与 `DBUS_SESSION_BUS_ADDRESS`，并对无 `systemctl` 的宿主机（如 macOS）做优雅降级。
4. **iOS 无 TUN 组网吞吐铁律**：EasyTier v2.6.4 上游 `socks5.rs` 默认 smoltcp `udp_rx_size = 8192`（仅容 7 个视频包）必致关键帧丢包 >90% 并触发 `-101` (`ML_ERROR_NO_VIDEO_FRAME`)。iOS 构建必须持续应用 [patch_easytier.py](ios/EasyTierBridge/patch_easytier.py)（`udp_fast_rx` 零拷贝直通 + 4 MB smoltcp 兜底 + 2 MB 内核 UDP 缓存 + `-O3`）。
5. **键盘注入铁律**：软键盘或文本输入的 ASCII 字符必须转换为标准 Win32 VK 按键序列（`LiSendKeyboardEvent2`，Shift 字符串行包裹 `VK_LSHIFT`），禁止对普通英文/符号走 `LiSendUtf8TextEvent`（会导致 Linux `Ctrl+Shift+U` 异常注入乱码）；仅中文/Emoji 等非 ASCII 走 UTF-8 通道。
6. **指针坐标铁律**：绝对鼠标坐标映射必须使用解码器实际呈现尺寸（`CMVideoFormatDescriptionGetPresentationDimensions`），严禁仅用请求分辨率估算黑边；坐标严格限制在 `0 ... (width - 1)` / `0 ... (height - 1)`；竖屏软键盘抬升画面时，`videoLayer.frame` 与坐标映射矩形必须同源一致。
7. **Linux 构建基线铁律**：通用 Linux Release 产物必须在 Ubuntu 22.04 LTS（glibc 2.35）环境构建并采用 `rustls`，禁止直接将高版本滚动/新 LTS 宿主机的动态链接产物当作通用发行包发布。
8. **发布前 & 发布后全桌面端实机端到端回归铁律（Mandatory Pre-Release & Post-Release Desktop E2E Gate）**：任何桌面端（macOS / Windows / Linux）发布前后，**严禁仅凭“编译通过”、“进程存在”或“UI 截屏”伪造成功**，必须真机跑通全链路：
   - **统一 Post-Release 全桌面端回归入口**：发布完成后必须在实机运行 `bash scripts/post-release-desktop-e2e.sh --macos --mac-targets "DA48=10.99.0.7:47989,5090=10.99.0.1:47989" --windows DA48 --linux 5090:~/nodedeck-build/artifacts/nodedeck_<ver>_amd64.deb --release v<ver>`（并由 `.github/workflows/post-release-desktop-e2e.yml` 自动校验 GitHub Release 资产与三端编译单测）。
   - **真出帧 / 真监听零伪造约束**：
     - **macOS**：`Tests/NodeDeckCoreTests/LiveStreamE2ETests.swift` 真实执行 mTLS `PairStatus=1` + `/launch` + `LiStartConnection`，断言收到真实 IDR 关键帧与 ≥ 10 视频帧且持续 3.5 秒不中断。
     - **Windows**：审计 `NodeDeck-OpenSSH`、`NodeDeck-Sunshine-TCP`（`-LocalPort @('47984','47989','48010')` 字符串数组，禁止逗号拼接单字符串）、`NodeDeck-Sunshine-UDP`（`@('47998-48000','48010')`）、`NodeDeck-EasyTier-UDP` 与零 `Block` 规则；审计 `host.conf` 具备 `%APPDATA%\NodeDeck\host.log` 可写日志路径与 `controller = disabled`（避免 27s+ ViGEmBus 卡死）；`inspect_local_host` / `start_local_host` 必须以 TCP `47989` 真实监听为准；验证 Windows 出向 SFTP/远控与其他端入向串流真出帧。
     - **Linux `.deb`**：构建自动执行 Stage 1（包结构审计 + 隔离 `HOME` 旧版证书无损迁移 + API/UI）；发布前后必须在实机执行 `bash linux/scripts/test-linux-deb.sh <deb> --live`，强制断言 `stream-last.log` 出现真实 `FIRST_FRAME_DECODED` 且首帧后继续存活 ≥ 3 秒 + SFTP/编码器/端口转发/GTK3+WebKit2 渲染全绿。
   - **终端启动器与管道约束**：Linux 端打开 SSH 终端必须兼容 Ubuntu 25.04+/GNOME 47+ 的 `ptyxis`（`ptyxis --new-window -- ssh ...`，禁传 `-e`）；桌面壳严禁保留未消费的 `stdout`/`stderr` PIPE，串流日志独立写入 `stream-last.log`。

---

## 第五条：TODO 路线图与待办账本（Roadmap & TODO Ledger）

> 按优先级分层推进；任何新特性落地后必须同步勾选并迁移至第三条。

### P0 — 近期高优体验完善与全端标杆对齐
- [ ] **仓库整理与 iOS 正式并入主干**：梳理并提交当前 `ios/` 完整工程与 `SunshineCryptoBridge.c` 修复，补齐 `README.md` / `README_zh.md` 的四端（macOS / Linux / Android / iOS）文档与源码构建说明。
- [ ] **macOS 旗舰持续强化（保持最强）**：
  - [ ] **AV1 硬件解码支持**（Apple Silicon M3+ VideoToolbox AV1 协商与解码管线）。
  - [ ] **HDR10 / 10-bit 色彩串流**（`VIDEO_FORMAT_H265_MAIN10` / PQ 色彩空间与 `AVSampleBufferDisplayLayer` EDR 渲染）。
  - [ ] **远端多显示器快速切换**：串流控制球内一键切换远端主机物理/虚拟显示器（或自动匹配客户端分辨率并退出还原）。
  - [ ] **内置轻量文件快传 / SFTP 面板**：在无 SMB3/NFS 场景下支持直接拖拽上传/下载远端文件，补齐桌面端免挂载快速传文件体验。
  - [ ] **串流截图与轻量录屏**：悬浮控制球一键截取远端高清画面到剪贴板/桌面。
- [ ] **iOS / iPadOS 移动端精细打磨**：
  - [ ] **`GCMouse` 硬件相对鼠标锁定增强**：开启相对鼠标锁定后接入 `GCMouse.current` 原始增量，突破屏幕边缘限制，畅玩 3D/CAD/FPS。
  - [ ] **悬浮虚拟鼠标快捷键栏（可选开关）**：对标 Android 提供可开关的底部左键锁定拖拽 / 左键 / 右键浮窗按钮，适配单手触屏精细操作。
  - [ ] **SFTP 进阶体验**：支持大文件传输进度条、取消传输、文本/图片/日志内嵌预览与批量操作。
  - [ ] **真正系统级 TUN 形态（可选分支）**：在具备 Apple 开发者证书的正式分发渠道提供 `NEPacketTunnelProvider` 真 VPN 扩展（与 LiveContainer 无 TUN 形态并行共存）。
- [ ] **Android 端反向同步近期修复**：
  - [ ] 同步软键盘 ASCII → Win32 VK 串行键码映射修复，消除 Linux 端 `LiSendUtf8TextEvent` 乱码。
  - [ ] 同步竖屏软键盘画面上抬并底边对齐键盘上沿逻辑。
  - [ ] 同步远端编码器面板的实时 `journalctl` 生效编码器回查与告警提示。
- [ ] **Linux 端体验补齐**：
  - [ ] Wayland（GNOME / KDE / Hyprland）下 KMS/PipeWire 采集权限一键诊断与自动修复引导。
  - [ ] 完成 Ubuntu 22.04 容器化构建链路，输出零依赖 `NodeDeck-x86_64.AppImage`。

### P1 — v3.0 Phase 2：Rust 单一真相源收口与 Linux 去 Python/GTK
（详见 [ARCHITECTURE_V3_RUST_FLUTTER.md](docs/ARCHITECTURE_V3_RUST_FLUTTER.md)）
- [ ] 将 `ControlPlaneClient`、`EasyTier` 配置与链路解析、`Sunshine` 协议、`SSH/Metrics` 解析与 `StreamQualityMath` 完整收口到 `crates/nodedeck-core`，补全单元与契约测试。
- [ ] 搭建 `app/`（Flutter）+ `crates/nodedeck-bridge`（`flutter_rust_bridge`）统一控制面板，**率先替换 `linux/nodedeck_linux.py`**，彻底告别 Linux 端 Python3/GTK3 ABI 脆性。
- [ ] Linux 端保持 `nodedeck-stream` 原生零拷贝硬件解码窗口，以 `AppImage` 为主发布形态、极简 `.deb` 仅负责 `systemd` 与 `setcap`。

### P2 — 全平台生态扩展与自动化工程
- [ ] **Windows 端（主控端 + 无头被控端）**：原生 D3D11/DXVA2/NVDEC 硬件解码 + Sunshine Windows 集成 + Wintun EasyTier 组网服务。
- [ ] **智能虚拟显示器与分辨率自适应**：连接时按主控端（Mac/iPad/手机）分辨率与刷新率自动创建或切换远端虚拟屏，断开后自动恢复原物理屏布局。
- [ ] **全平台 CI/CD 自动化发布矩阵**：GitHub Actions 一键产出 macOS（arm64 `.zip/.dmg`）、Linux（Ubuntu 22.04 基线 `.AppImage/.deb`）、Android（`.apk`）、iOS（`.ipa`）及 `SHA256SUMS`。
- [ ] **Control Plane 工程化**：提供 Docker Compose 一键部署镜像、设备分组/标签管理、多账号切换、审计日志与可选轻量 Web 状态页。

### P3 — 长期进阶能力
- [ ] **音频双向穿透**：客户端麦克风音频回传远端主机，支持远程语音、会议与录音。
- [ ] **串流窗口文件直拖**：在 macOS / Linux / iPadOS 串流画面中直接拖入文件，自动经 SFTP 落盘远端当前桌面/目录。
- [ ] **集群监控墙与批量运维**：支持实验室/HPC 多节点同屏缩略遥测视图、GPU 空闲告警与多机批量 SSH 命令执行。
- [ ] **v3.0 Phase 3（渐进统一）**：在验证 Flutter External Texture / PlatformView 达到与原生 SwiftUI/Compose 同等流畅度与系统级手感前，**绝不强行淘汰 macOS 原生 SwiftUI 旗舰端**。

---

## 第六条：变更治理与完成定义（Definition of Done）

任何新功能提交、Bug 修复或平台移植，必须同时满足以下全部条件方可视为完成：

1. **标杆对照**：功能设计已对照 macOS 旗舰版核对，无隐性缩水，且遵守第四条全部工程不变量。
2. **文案洁净**：中英文双语完整，无任何开发者补丁括号说明或调试提示。
3. **验证闭环**：核心逻辑通过编译与测试（`swift test` / `cargo test` / 真机打包实测），跨平台改动同步检查两端交互一致性。
4. **文档同步**：新增或改变架构边界、工程不变量、已实现功能或 TODO 状态时，**同步更新本宪法**。
