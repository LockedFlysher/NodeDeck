# NodeDeck Peer File Transfer Protocol (v1)

Canonical cross-platform contract shared between **macOS (`Sources/NodeDeckCore/PeerFileTransfer.swift`)** and **Windows/Linux (`crates/nodedeck-win/src/peer_fs.rs`)** so all desktop clients remain protocol-identical and support **Zero-SSH file transfer** across same-account EasyTier / LAN peers.

## 1. Port & Security Boundary
- Default TCP port: **`48025`**
- Bind address: `0.0.0.0:48025` (starts immediately without waiting for virtual NIC bring-up).
- **Dual security gate on every connection**:
  1. Source IPv4 must be loopback or private/mesh (`127.0.0.0/8`, `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `100.64.0.0/10` CGNAT). Public internet peers are immediately rejected (`403`).
  2. Header `X-NodeDeck-Mesh-Auth` must match (constant-time) the account-derived token:
     ```
     token = lowercase_hex(SHA256("nodedeck-peer-fs-v1:" + networkName + ":" + networkSecret))
     ```
     When the local device is signed out (empty `networkName` or `networkSecret`), all requests are rejected (`401`).

## 2. Endpoints
All JSON responses include `"ok": true|false`.

| Method | Path | Request | Response |
| --- | --- | --- | --- |
| `GET` | `/peer/v1/ping` | — | `{"ok":true,"protocol":1,"platform":"macos"\|"windows"\|"linux","hostname":"...","home":"..."}` |
| `POST` | `/peer/v1/list` | `{"path":"~"}` | `{"ok":true,"cwd":"...","home":"...","entries":[{"name","path","is_dir","size","modified"}]}` |
| `POST` | `/peer/v1/mkdir` | `{"path":"..."}` | `{"ok":true,"path":"..."}` |
| `POST` | `/peer/v1/delete` | `{"path":"..."}` | `{"ok":true}` |
| `POST` | `/peer/v1/stat` | `{"path":"..."}` | `{"ok":true,"exists":true\|false,"is_dir":false,"size":0}` |
| `POST` | `/peer/v1/upload?dir=<enc>&name=<enc>&conflict=<overwrite\|skip\|rename>` | Raw binary body (`Content-Length`) | `{"ok":true,"path":"<final>","bytes":123,"skipped":false}` |
| `GET` | `/peer/v1/download?path=<enc>` | — | Raw binary stream (`Content-Length`, 64 KiB chunks) |

## 3. Conflict Policy & Deterministic Rename
- `overwrite`: replace destination atomically via temp file + rename.
- `skip`: leave destination untouched and mark task `skipped`.
- `rename`: generate first unused sibling name:
  - File with extension (`dotIdx > 0`): `<stem> (<n>)<ext>` (e.g. `photo.png` -> `photo (1).png`).
  - Folder or extensionless/hidden file (`.env`): `<name> (<n>)` (e.g. `docs` -> `docs (1)`).

## 4. Capability Matrix & Transport Priority
- `supportsFileTransfer = supportsSSH || fileAgentReachable`
- When opening File Transfer:
  1. If authenticated Peer File Agent (`TCP 48025`) responds to `/peer/v1/ping` -> use **Peer File Agent** (Zero-SSH, <10 ms directory listing, exact 64 KiB streaming progress & instant cancel).
  2. Otherwise, if SSH is reachable -> use **Multiplexed SSH Streaming** (`ControlMaster`, raw binary stdin/stdout streaming for files, cancellable `scp -r` for directories).
