# NodeDeck

<p align="center">
  <img src="docs/icon.png" alt="NodeDeck icon" width="128" />
</p>

<p align="center">
  <a href="README_zh.md"><strong>简体中文</strong></a> ·
  <a href="https://lockedflysher.github.io/NodeDeck/"><strong>Project Page</strong></a> ·
  <a href="#friends-lan-co-op-gaming">LAN Co-op Gaming</a> ·
  <a href="#highlights">Features</a> ·
  <a href="#install--upgrade">Install</a>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Version-v3.2.0-0ea5e9?style=flat-square" alt="v3.2.0" />
  <img src="https://img.shields.io/badge/Platforms-macOS%20%7C%20Windows%20%7C%20Linux%20%7C%20iOS%20%7C%20Android-1f6f78?style=flat-square" alt="All 5 Platforms" />
  <img src="https://img.shields.io/badge/P2P%20Mesh-EasyTier%20UDP%20Direct-2d6a4f?style=flat-square" alt="P2P Mesh" />
  <img src="https://img.shields.io/badge/License-MIT%20%2B%20GPL--3.0-4a5568?style=flat-square" alt="License" />
</p>

> [!IMPORTANT]
> **Latest Release `v3.2.0` — End-to-End Security Architecture Hardening & Consolidation!**
> - **Local UI API Hardening (Tailscale LocalAPI + Syncthing CSRF Pattern)**: Per-launch CSPRNG `X-NodeDeck-UI-Token` authentication, strict loopback `Host` & `Origin`/`Referer` validation, and `X-Frame-Options: DENY` eliminate DNS-rebinding and cross-site CSRF risks on Windows & Linux desktop clients.
> - **Strict Mesh Boundary & Credential Guard (TCP 48025 & UDP 28445)**: Peer File/Clipboard Agent (`TCP 48025`) now accepts ONLY encrypted private mesh (`10.99.0.0/16`) and loopback traffic and blocks remote access to credential stores and SSH private keys (`403 Protected Path`); Room Voice (`UDP 28445`) verifies every incoming packet strictly against active `10.100.0.0/16` room peers.
> - **Hashed Control Plane Tokens, OS CSPRNG, Owner-Only ACLs & Zero-Restart Live Revocation**: Control Plane stores only SHA-256 hashed bearer/guest tokens in SQLite (with automatic migration) and trusts `X-Real-IP` only from loopback reverse proxies; OS CSPRNG (`getrandom`) + cross-platform owner-only file permissions (`0600` / Windows `icacls`); password rotation and revocation immediately unpair active clients via Sunshine's live Web API with zero restart.

**NodeDeck** is a native 5-platform (**macOS, Windows, Linux, iOS/iPadOS, Android**) private P2P mesh, hardware-accelerated remote desktop, and cross-device operations deck.

It turns your personal machines and your friends' PCs into a single ultra-low-latency private LAN — making it both a **zero-server co-op gaming powerhouse (Minecraft, Project Zomboid, Terraria, Palworld, etc.)** and a 4K/120Hz remote desktop & workstation control center.

---

## 🎮 Friends LAN Co-op Gaming (Headline Highlight)

Stop renting monthly cloud game servers, fighting router port forwarding, or suffering through throttled relay lobbies just to play co-op with friends.

NodeDeck embeds a pure-Rust **EasyTier full-mesh P2P virtual LAN**:
- **No Cloud Game Server · No Public IP · No Router Port Forwarding**: Friends install NodeDeck and join your private mesh — every PC automatically gets a stable virtual LAN IP (e.g., `10.99.0.x`) with direct UDP NAT hole-punching.
- **Works Out-of-the-Box with Every LAN / Self-Hosted Co-op Game**:
  - **Minecraft (Vanilla & Heavy Modpacks)**: Click "Open to LAN" or run a local server — friends connect straight to `10.99.0.x:<port>`.
  - **Project Zomboid**: Click "Host" in-game and share your virtual IP (`10.99.0.x:16261`) — mods sync smoothly over direct P2P.
  - **Terraria, Palworld, Stardew Valley, Don't Starve Together, Civilization, Stellaris**, and any classic LAN game work effortlessly.
- **Play on Thin Laptops or iPads via 4K/120Hz Streaming**: Friends without a gaming GPU can stream directly from your desktop via NodeDeck's built-in hardware remote desktop with relative mouse lock!

---

## Highlights

- **Native Across All 5 Platforms**
  - **macOS** (SwiftUI + VideoToolbox + built-in headless host), **Windows** (Rust + D3D11/SDL2 + **0.0 MB VRAM / ~6 MB RAM** lazy-WebView2 tray mode), **Linux** (Rust + FFmpeg VAAPI/NVDEC + SDL2 + multi-user `:99` isolation), **iOS / iPadOS** (No-TUN mesh + latency-first adaptive quality + direct floating keyboard), and **Android** (MediaCodec + direct IME input).
- **True Seamless Bidirectional Clipboard Sync**
  - Zero manual Push/Pull buttons: automatic sub-20ms bidirectional sync over encrypted Mesh (`TCP 48025` `/peer/v1/clipboard` with `?since=<hash>` optimization and automatic hardened SSH fallback), working seamlessly even when the stream window loses focus.
- **Universal Windows & Linux GPU / 64-bit VRAM Telemetry**
  - Full live telemetry across **NVIDIA (`nvidia-smi`), AMD Radeon, and Intel Iris/Arc** using 64-bit registry `qwMemorySize` (fixing the 32-bit 4095 MB cap) + live Windows WDDM GPU Adapter Memory & Engine Utilization counters, automatically filtering out virtual display adapters.
- **Zero-SSH Peer File Transfer**
  - High-speed direct P2P file and modpack transfers across all 5 platforms with live progress, conflict policies, and cancellation.
- **Display Wake, Keep-Awake & 5-Platform Wake-on-LAN**
  - Automatic display wake & sleep prevention on Windows, macOS, and Linux plus one-click WoL magic packets from all 5 platforms.
- **One-Click Verified Updates & DevOps Toolkit**
  - Built-in SHA-256 verified GitHub Release updater, plus OpenSSH terminal, `-L/-R/-D` port forwarding, VS Code Remote-SSH workspaces, and Finder directory mounts.

---

## Install & Upgrade

Download `v3.2.0` from [GitHub Releases](https://github.com/LockedFlysher/NodeDeck/releases/latest) (all assets verified via `SHA256SUMS.txt`):

| Platform | Package | Notes |
| --- | --- | --- |
| **macOS** (Apple Silicon, 14+) | `NodeDeck-macos-arm64-v3.2.0.zip` | Drag `NodeDeck.app` to `/Applications`; if Gatekeeper warns, run `xattr -dr com.apple.quarantine "/Applications/NodeDeck.app"` |
| **Windows** (10/11 x64) | `NodeDeck-windows-x86_64-v3.2.0.msi` | All-in-one installer (0 MB VRAM tray UI + mesh daemon + host) |
| **Linux** (Ubuntu / Debian x64) | `nodedeck_3.2.0_amd64.deb` | `sudo apt install ./nodedeck_3.2.0_amd64.deb` |
| **iOS / iPadOS** (17+) | `NodeDeck-ios-arm64-v3.2.0.ipa` | Install via AltStore / SideStore / TrollStore |
| **Android** (9+ arm64) | `NodeDeck-android-arm64-v3.2.0.apk` | Direct APK install |

---

## License & Third-Party Notices

- NodeDeck's first-party Swift, Rust, and Kotlin code is licensed under the **MIT License** ([LICENSE](LICENSE)).
- Embeds `moonlight-common-c` (**GPL-3.0**) and compiles headless `Sunshine` (`third_party/sunshine` → `nodedeck-host`, **GPL-3.0**) from source. See [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md).
