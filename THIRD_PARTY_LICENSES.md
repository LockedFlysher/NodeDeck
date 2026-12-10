# Third-Party Open-Source Licenses & Acknowledgments

NodeDeck's first-party Swift, Rust, Kotlin, and Python source code is licensed under the **MIT License** (see `LICENSE`).
NodeDeck respectfully builds upon and incorporates the following open-source software projects:

| Component | Path / Artifact | Upstream Repository | License | Compliance Notes |
| :--- | :--- | :--- | :--- | :--- |
| **Sunshine (`nodedeck-host`)** | `third_party/sunshine` / embedded headless host (`NodeDeckHost.app`, `/opt/nodedeck/host`, Windows `sunshine.exe`) | https://github.com/LizardByte/Sunshine | **GPL-3.0** | Headless remote desktop host engine compiled from source / bundled out-of-process. Full GPL-3.0 obligations apply; source and modifications are publicly available. |
| **Moonlight (`moonlight-common-c`)** | `Sources/CMoonlightCommon/src/` & Android/iOS/Windows/Linux stream clients | https://github.com/moonlight-stream/moonlight-common-c | **GPL-3.0** | Low-latency game/desktop streaming protocol client library. Combined binaries statically linking `moonlight-common-c` are distributed in full compliance with GPL-3.0 with corresponding source code. |
| **EasyTier** | Bundled `easytier-core` / `easytier-cli` / iOS & Android Rust FFI | https://github.com/EasyTier/EasyTier | **LGPL-3.0** | Pure-Rust decentralized P2P virtual LAN mesh networking engine providing encrypted tunnels & UDP NAT hole-punching. LGPL-3.0 license and copyright notices are preserved. |
| **ENet** | `Sources/CMoonlightCommon/enet/` | https://github.com/cgutman/enet | **MIT** | Permissive; copyright notice preserved in source headers. |
| **nanors** | `Sources/CMoonlightCommon/nanors/` | https://github.com/sleepybishop/nanors | **MIT** | Permissive; copyright notice preserved in source headers. |
| **OpenSSL 3** | Linked statically / dynamically (`libcrypto`) | https://github.com/openssl/openssl | **Apache-2.0** | Compatible with GPL-3.0 and MIT. |
| **Opus** | Linked statically / dynamically (`libopus`) | https://github.com/xiph/opus | **BSD-3-Clause** | Permissive; compatible with GPL-3.0 and MIT. |
| **FFmpeg & SDL2** | Windows & Linux `nodedeck-stream` | https://ffmpeg.org / https://libsdl.org | **GPL/LGPL & zlib** | Hardware video decoding & rendering libraries; license terms preserved. |

## Distribution Guidance
- NodeDeck acknowledges and credits the authors and communities of **Sunshine**, **Moonlight**, and **EasyTier**, without whom this project would not be possible.
- Public binary distributions include complete corresponding source code and preserve all upstream GPL-3.0, LGPL-3.0, Apache-2.0, BSD, and MIT copyright notices and license texts.
