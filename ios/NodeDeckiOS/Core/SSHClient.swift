import Foundation
import UIKit

struct SSHExecResult: Sendable {
    let transportCode: Int32
    let exitCode: Int32
    let stdout: String
    let stderr: String

    var succeeded: Bool { transportCode == 0 && exitCode == 0 }
}

enum SSHError: LocalizedError {
    case keygenFailed
    case authOrTransportFailed(String)
    case remoteCommandFailed(Int32, String)

    var errorDescription: String? {
        switch self {
        case .keygenFailed:
            return "Failed to generate local Ed25519 SSH keypair."
        case .authOrTransportFailed(let msg):
            return msg
        case .remoteCommandFailed(let code, let msg):
            return msg.isEmpty ? "Remote command failed (exit \(code))." : msg
        }
    }
}

enum HostProfileReconcileResult: Equatable, Sendable {
    case upToDate
    case updated(restarted: Bool, activeEncoder: String?, encoderWarning: String?)
}

// MARK: - Interactive PTY Shell Session Wrapper

final class SSHShellSession: @unchecked Sendable {
    private var handle: NDSshShellHandle?
    private let lock = NSLock()

    init(
        host: String,
        port: Int,
        username: String,
        password: String,
        privKeyPath: String,
        pubKeyPath: String,
        keyPassphrase: String,
        cols: Int,
        rows: Int
    ) throws {
        var errPtr: UnsafeMutablePointer<CChar>? = nil
        let h: NDSshShellHandle? = host.withCString { cHost in
            username.withCString { cUser in
                password.withCString { cPass in
                    privKeyPath.withCString { cPriv in
                        pubKeyPath.withCString { cPub in
                            keyPassphrase.withCString { cPhrase in
                                nd_ssh_shell_open(
                                    cHost,
                                    Int32(port),
                                    cUser,
                                    cPass,
                                    cPriv,
                                    cPub,
                                    cPhrase,
                                    Int32(cols),
                                    Int32(rows),
                                    &errPtr
                                )
                            }
                        }
                    }
                }
            }
        }
        guard let h else {
            let msg = errPtr.map { String(cString: $0) } ?? "Failed to open SSH shell"
            if let errPtr { nd_ssh_free(errPtr) }
            throw SSHError.authOrTransportFailed(msg)
        }
        self.handle = h
    }

    deinit {
        close()
    }

    func read(maxBytes: Int = 4096, timeoutMs: Int32 = 30) -> Data? {
        lock.lock()
        guard let h = handle else {
            lock.unlock()
            return nil
        }
        lock.unlock()

        var buf = [UInt8](repeating: 0, count: maxBytes)
        let n = nd_ssh_shell_read(h, &buf, Int32(maxBytes), timeoutMs)
        if n > 0 {
            return Data(buf.prefix(Int(n)))
        }
        if n == 0 {
            return Data()
        }
        return nil
    }

    @discardableResult
    func write(_ data: Data) -> Bool {
        lock.lock()
        guard let h = handle else {
            lock.unlock()
            return false
        }
        lock.unlock()
        guard !data.isEmpty else { return true }
        return data.withUnsafeBytes { ptr in
            guard let base = ptr.bindMemory(to: UInt8.self).baseAddress else { return false }
            return nd_ssh_shell_write(h, base, Int32(data.count)) >= 0
        }
    }

    func resize(cols: Int, rows: Int) {
        lock.lock()
        guard let h = handle else {
            lock.unlock()
            return
        }
        lock.unlock()
        _ = nd_ssh_shell_resize(h, Int32(cols), Int32(rows))
    }

    func close() {
        lock.lock()
        let h = handle
        handle = nil
        lock.unlock()
        if let h {
            nd_ssh_shell_close(h)
        }
    }
}

// MARK: - Unified SSH / Telemetry / Clipboard / PortForward / SFTP Client

final class SSHClient: @unchecked Sendable {
    static let shared = SSHClient()

    private let lock = NSLock()
    private var activeForwards: [UUID: NDSshForwardHandle] = [:]

    private init() {}

    static var sshDirectoryURL: URL {
        SunshineClient.appSupportDirectoryURL.appendingPathComponent("ssh", isDirectory: true)
    }

    static var privateKeyURL: URL {
        sshDirectoryURL.appendingPathComponent("id_ed25519")
    }

    static var publicKeyURL: URL {
        sshDirectoryURL.appendingPathComponent("id_ed25519.pub")
    }

    // MARK: - Key Management (Default Ed25519 + Custom Imported Keys)

    func ensureKeyPair(deviceName: String = "iPad") throws -> (privateKeyPath: String, publicKeyPath: String, publicKey: String) {
        lock.lock()
        defer { lock.unlock() }

        let dir = Self.sshDirectoryURL
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let privURL = Self.privateKeyURL
        let pubURL = Self.publicKeyURL

        if !FileManager.default.fileExists(atPath: privURL.path) ||
            !FileManager.default.fileExists(atPath: pubURL.path) {
            let safeComment = "nodedeck-\(deviceName)"
                .replacingOccurrences(of: " ", with: "-")
                .replacingOccurrences(of: "\n", with: "")
            let rc = nd_ssh_keygen_ed25519(privURL.path, pubURL.path, safeComment)
            guard rc == 0 else {
                throw SSHError.keygenFailed
            }
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: privURL.path)
        }

        let pub = (try? String(contentsOf: pubURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !pub.isEmpty else {
            throw SSHError.keygenFailed
        }
        return (privURL.path, pubURL.path, pub)
    }

    func listPrivateKeys() -> [String] {
        _ = try? ensureKeyPair()
        let dir = Self.sshDirectoryURL
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        return items
            .filter { !$0.hasSuffix(".pub") && !$0.hasPrefix(".") }
            .sorted()
    }

    func savePrivateKey(name: String, pem: String) throws -> String {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        guard !clean.isEmpty, pem.contains("PRIVATE KEY") else {
            throw SSHError.authOrTransportFailed("无效的私钥名称或 PEM 内容。")
        }
        try FileManager.default.createDirectory(at: Self.sshDirectoryURL, withIntermediateDirectories: true)
        let dest = Self.sshDirectoryURL.appendingPathComponent(clean)
        try (pem.trimmingCharacters(in: .whitespacesAndNewlines) + "\n").write(to: dest, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dest.path)
        return clean
    }

    func deletePrivateKey(name: String) {
        guard name != "id_ed25519" else { return }
        let priv = Self.sshDirectoryURL.appendingPathComponent(name)
        let pub = Self.sshDirectoryURL.appendingPathComponent("\(name).pub")
        try? FileManager.default.removeItem(at: priv)
        try? FileManager.default.removeItem(at: pub)
    }

    func resolveKeyPaths(privateKeyName: String?) -> (privPath: String, pubPath: String) {
        if let name = privateKeyName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            let customPriv = Self.sshDirectoryURL.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: customPriv.path) {
                let customPub = Self.sshDirectoryURL.appendingPathComponent("\(name).pub")
                let pubPath = FileManager.default.fileExists(atPath: customPub.path) ? customPub.path : ""
                return (customPriv.path, pubPath)
            }
        }
        let keys = try? ensureKeyPair()
        return (keys?.privateKeyPath ?? "", keys?.publicKeyPath ?? "")
    }

    // MARK: - SSH Config Parser (Import ~/.ssh/config)

    static func parseSSHConfig(_ raw: String) -> [HostRecord] {
        var records: [HostRecord] = []
        var currentAliases: [String] = []
        var hostName: String = ""
        var user: String = ""
        var port: Int = 22
        var proxyJump: String? = nil

        func flush() {
            guard let primary = currentAliases.first, !primary.isEmpty else { return }
            let targetAddr = hostName.isEmpty ? primary : hostName
            let alts = Array(currentAliases.dropFirst())
            records.append(HostRecord(
                alias: primary,
                address: targetAddr,
                sshUser: user,
                sshPort: port,
                proxyJump: proxyJump,
                alternateAliases: alts.isEmpty ? nil : alts,
                platform: "linux",
                source: .manual
            ))
        }

        for rawLine in raw.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let parts = trimmed.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" })
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            guard parts.count == 2 else { continue }
            let key = parts[0].lowercased()
            let val = parts[1]

            switch key {
            case "host":
                flush()
                let aliases = val.split(whereSeparator: \.isWhitespace)
                    .map(String.init)
                    .filter { !$0.contains("*") && !$0.contains("?") && !$0.hasPrefix("!") }
                currentAliases = aliases
                hostName = ""
                user = ""
                port = 22
                proxyJump = nil
            case "hostname":
                hostName = val
            case "user":
                user = val
            case "port":
                if let p = Int(val), (1...65535).contains(p) { port = p }
            case "proxyjump":
                proxyJump = val
            default:
                break
            }
        }
        flush()
        return records
    }

    // MARK: - TCP Probe & Command Exec

    func tcpProbe(host: String, port: Int, timeoutMs: Int32 = 3000) async -> Int? {
        await Task.detached(priority: .utility) {
            let rc = host.withCString { cHost in
                nd_ssh_tcp_probe(cHost, Int32(port), timeoutMs)
            }
            return rc > 0 ? Int(rc) : nil
        }.value
    }

    func exec(
        host: String,
        port: Int = 22,
        username: String,
        password: String = "",
        privateKeyName: String? = nil,
        keyPassphrase: String = "",
        command: String,
        stdinData: Data? = nil,
        timeoutSec: Int32 = 18
    ) async throws -> SSHExecResult {
        let resolved = resolveKeyPaths(privateKeyName: privateKeyName)
        let privPath = resolved.privPath
        let pubPath = resolved.pubPath

        return try await Task.detached(priority: .userInitiated) {
            var exitCode: Int32 = -1
            var outPtr: UnsafeMutablePointer<CChar>? = nil
            var errPtr: UnsafeMutablePointer<CChar>? = nil

            let rc: Int32 = host.withCString { cHost in
                username.withCString { cUser in
                    password.withCString { cPass in
                        privPath.withCString { cPriv in
                            pubPath.withCString { cPub in
                                keyPassphrase.withCString { cPhrase in
                                    command.withCString { cCmd in
                                        if let stdinData, !stdinData.isEmpty {
                                            return stdinData.withUnsafeBytes { rawBuf in
                                                let base = rawBuf.bindMemory(to: CChar.self).baseAddress
                                                return nd_ssh_exec_stdin(
                                                    cHost, Int32(port), cUser, cPass, cPriv, cPub, cPhrase,
                                                    cCmd, base, Int32(stdinData.count), timeoutSec,
                                                    &exitCode, &outPtr, &errPtr
                                                )
                                            }
                                        } else {
                                            return nd_ssh_exec_stdin(
                                                cHost, Int32(port), cUser, cPass, cPriv, cPub, cPhrase,
                                                cCmd, nil, 0, timeoutSec,
                                                &exitCode, &outPtr, &errPtr
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }

            let stdoutStr = outPtr.map { String(cString: $0) } ?? ""
            let stderrStr = errPtr.map { String(cString: $0) } ?? ""
            if let outPtr { nd_ssh_free(outPtr) }
            if let errPtr { nd_ssh_free(errPtr) }

            if rc != 0 {
                throw SSHError.authOrTransportFailed(stderrStr.isEmpty ? "SSH failed (code \(rc))" : stderrStr)
            }
            return SSHExecResult(transportCode: rc, exitCode: exitCode, stdout: stdoutStr, stderr: stderrStr)
        }.value
    }

    // MARK: - Full macOS-Parity Remote Metrics Collector (CPU / Mem / Swap / Disk / NVIDIA + AMD GPU / Slurm / Top 5 Procs / Sunshine)

    static let fullMetricsScript = #"""
printf 'NODEDECK_BEGIN\n'
printf 'HOSTNAME=%s\n' "$(hostname 2>/dev/null)"
if [ -r /etc/os-release ]; then
  printf 'OS=%s\n' "$(. /etc/os-release 2>/dev/null; printf '%s' "${PRETTY_NAME:-${NAME:-Linux}}")"
elif command -v sw_vers >/dev/null 2>&1; then
  printf 'OS=macOS %s\n' "$(sw_vers -productVersion 2>/dev/null)"
else
  printf 'OS=%s\n' "$(uname -s 2>/dev/null || printf Unix)"
fi
printf 'KERNEL=%s\n' "$(uname -sr 2>/dev/null)"
printf 'ARCH=%s\n' "$(uname -m 2>/dev/null)"
printf 'HOME_DIR=%s\n' "${HOME:-}"
if [ -r /proc/cpuinfo ]; then
  printf 'CPU_MODEL=%s\n' "$(awk -F: '/model name|Model/ {gsub(/^ +/, "", $2); print $2; exit}' /proc/cpuinfo 2>/dev/null)"
elif command -v sysctl >/dev/null 2>&1; then
  printf 'CPU_MODEL=%s\n' "$(sysctl -n machdep.cpu.brand_string 2>/dev/null || true)"
fi
printf 'CPU_CORES=%s\n' "$(getconf _NPROCESSORS_ONLN 2>/dev/null || nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || printf 0)"
if [ -r /proc/stat ]; then
  set -- $(awk '/^cpu / {print $2,$3,$4,$5,$6,$7,$8,$9; exit}' /proc/stat 2>/dev/null)
  cpu_total_1=$(( ${1:-0} + ${2:-0} + ${3:-0} + ${4:-0} + ${5:-0} + ${6:-0} + ${7:-0} + ${8:-0} ))
  cpu_idle_1=$(( ${4:-0} + ${5:-0} ))
  sleep 0.25 2>/dev/null || sleep 1
  set -- $(awk '/^cpu / {print $2,$3,$4,$5,$6,$7,$8,$9; exit}' /proc/stat 2>/dev/null)
  cpu_total_2=$(( ${1:-0} + ${2:-0} + ${3:-0} + ${4:-0} + ${5:-0} + ${6:-0} + ${7:-0} + ${8:-0} ))
  cpu_idle_2=$(( ${4:-0} + ${5:-0} ))
  printf 'CPU_USAGE=%s\n' "$(awk -v t1="$cpu_total_1" -v i1="$cpu_idle_1" -v t2="$cpu_total_2" -v i2="$cpu_idle_2" 'BEGIN { dt=t2-t1; di=i2-i1; if (dt > 0) printf "%.1f", 100*(dt-di)/dt; else printf "0.0" }')"
else
  cpu_u=$(top -l 1 -n 0 2>/dev/null | awk -F'[:%, ]+' '/CPU usage/ {printf "%.1f", $3 + $5; exit}')
  if [ -z "$cpu_u" ]; then
    ncpu=$(sysctl -n hw.ncpu 2>/dev/null || printf 1)
    cpu_u=$(ps -A -o %cpu 2>/dev/null | awk -v n="${ncpu:-1}" '{s+=$1} END {v=(n>0?s/n:s); if(v>100) v=100; printf "%.1f", v}')
  fi
  printf 'CPU_USAGE=%s\n' "${cpu_u:-0.0}"
fi
if [ -r /proc/loadavg ]; then
  set -- $(cat /proc/loadavg 2>/dev/null)
  printf 'LOAD1=%s\nLOAD5=%s\nLOAD15=%s\n' "${1:-0}" "${2:-0}" "${3:-0}"
else
  set -- $(uptime 2>/dev/null | sed 's/.*load average[s]*: //' | tr ',' ' ')
  printf 'LOAD1=%s\nLOAD5=%s\nLOAD15=%s\n' "${1:-0}" "${2:-0}" "${3:-0}"
fi
if [ -r /proc/uptime ]; then
  printf 'UPTIME_SECONDS=%s\n' "$(awk '{printf "%d", $1}' /proc/uptime 2>/dev/null)"
elif command -v sysctl >/dev/null 2>&1; then
  boot_s=$(sysctl -n kern.boottime 2>/dev/null | awk -F'[=, ]+' '{for(i=1;i<=NF;i++) if($i=="sec") {print $(i+1); exit}}')
  now_s=$(date +%s 2>/dev/null)
  [ "${boot_s:-0}" -gt 1000000000 ] && [ "${now_s:-0}" -gt "$boot_s" ] && printf 'UPTIME_SECONDS=%s\n' "$((now_s - boot_s))"
fi
if [ -r /proc/meminfo ]; then
  mem_total_kb=$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null)
  mem_available_kb=$(awk '/^MemAvailable:/ {print $2; exit}' /proc/meminfo 2>/dev/null)
  [ -z "$mem_available_kb" ] && mem_available_kb=$(awk '/^MemFree:/ {print $2; exit}' /proc/meminfo 2>/dev/null)
  swap_total_kb=$(awk '/^SwapTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null)
  swap_free_kb=$(awk '/^SwapFree:/ {print $2; exit}' /proc/meminfo 2>/dev/null)
  printf 'MEM_TOTAL=%s\n' "$(( ${mem_total_kb:-0} * 1024 ))"
  printf 'MEM_AVAILABLE=%s\n' "$(( ${mem_available_kb:-0} * 1024 ))"
  printf 'SWAP_TOTAL=%s\n' "$(( ${swap_total_kb:-0} * 1024 ))"
  printf 'SWAP_FREE=%s\n' "$(( ${swap_free_kb:-0} * 1024 ))"
elif command -v sysctl >/dev/null 2>&1; then
  mem_t=$(sysctl -n hw.memsize 2>/dev/null || printf 0)
  printf 'MEM_TOTAL=%s\n' "$mem_t"
  if command -v vm_stat >/dev/null 2>&1; then
    pg_sz=$(pagesize 2>/dev/null || printf 16384)
    free_p=$(vm_stat 2>/dev/null | awk '/Pages free:|Pages inactive:|Pages speculative:/ {gsub(/\./,"",$NF); s+=$NF} END {print s+0}')
    printf 'MEM_AVAILABLE=%s\n' "$(( free_p * pg_sz ))"
  fi
fi
if [ "$(uname -s 2>/dev/null)" = "Darwin" ]; then
  df -Pk / 2>/dev/null | awk 'NR==2 {t=$2*1024; a=$4*1024; u=(t>=a ? t-a : $3*1024); printf "DISK_TOTAL=%d\nDISK_USED=%d\nDISK_AVAILABLE=%d\n", t, u, a}'
else
  df -Pk / 2>/dev/null | awk 'NR==2 {printf "DISK_TOTAL=%d\nDISK_USED=%d\nDISK_AVAILABLE=%d\n", $2*1024, $3*1024, $4*1024}'
fi
if command -v nvidia-smi >/dev/null 2>&1; then
  nvidia-smi --query-gpu=name,utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw --format=csv,noheader,nounits 2>/dev/null | while IFS= read -r gpu_line; do
    [ -n "$gpu_line" ] && printf 'GPU=%s, active\n' "$gpu_line"
  done
fi
for card_dev in /sys/class/drm/card[0-9]*/device; do
  [ -f "$card_dev/vendor" ] || continue
  vendor=$(cat "$card_dev/vendor" 2>/dev/null)
  [ "$vendor" = "0x1002" ] || continue
  dev_id=$(cat "$card_dev/device" 2>/dev/null | tr 'A-F' 'a-f')
  slot=$(awk -F= '/^PCI_SLOT_NAME=/ {print $2}' "$card_dev/uevent" 2>/dev/null)
  gpu_name=$(cat "$card_dev/product_name" 2>/dev/null)
  if [ -z "$gpu_name" ] && [ -n "$slot" ] && command -v lspci >/dev/null 2>&1; then
    pci_desc=$(lspci -s "${slot#0000:}" 2>/dev/null | sed 's/^[^:]*: [^:]*: //')
    bracket=$(printf '%s' "$pci_desc" | sed -n 's/.*\[\(Radeon[^]]*\)\].*/AMD \1/p')
    [ -n "$bracket" ] && gpu_name="$bracket"
  fi
  [ -z "$gpu_name" ] && gpu_name="AMD Radeon GPU ($dev_id)"
  pstate=$(cat "$card_dev/power/runtime_status" 2>/dev/null)
  util=$(cat "$card_dev/gpu_busy_percent" 2>/dev/null)
  [ -z "$util" ] && [ "$pstate" = "suspended" ] && util="0"
  vram_used=""
  vram_total=""
  [ -f "$card_dev/mem_info_vram_used" ] && vram_used=$(awk '{printf "%.0f", $1/1048576}' "$card_dev/mem_info_vram_used" 2>/dev/null)
  [ -f "$card_dev/mem_info_vram_total" ] && vram_total=$(awk '{printf "%.0f", $1/1048576}' "$card_dev/mem_info_vram_total" 2>/dev/null)
  temp=""
  pwr=""
  for hm in "$card_dev"/hwmon/hwmon*; do
    [ -d "$hm" ] || continue
    t_raw=$(cat "$hm/temp1_input" 2>/dev/null)
    [ -n "$t_raw" ] && temp=$(awk -v v="$t_raw" 'BEGIN {printf "%.0f", v/1000}')
    p_raw=$(cat "$hm/power1_average" 2>/dev/null || cat "$hm/power1_input" 2>/dev/null)
    [ -n "$p_raw" ] && pwr=$(awk -v v="$p_raw" 'BEGIN {printf "%.1f", v/1000000}')
    break
  done
  printf 'GPU=%s, %s, %s, %s, %s, %s, %s\n' "$gpu_name" "${util:-N/A}" "${vram_used:-N/A}" "${vram_total:-N/A}" "${temp:-N/A}" "${pwr:-N/A}" "${pstate:-active}"
done
if command -v sinfo >/dev/null 2>&1; then
  printf 'SLURM=1\n'
  sinfo -h -N -o '%N|%P|%T|%C|%m|%G|%f' 2>/dev/null | awk -F'|' '{ nodes[$1]=$0 } END { for (node in nodes) print "SLURM_NODE=" nodes[node] }'
fi
ps -ww -eo pcpu=,pmem=,args= --sort=-pcpu 2>/dev/null | head -n 5 | awk 'NF >= 3 { cpu=$1; mem=$2; $1=""; $2=""; sub(/^[[:space:]]+/, ""); gsub(/\|/, " "); if (length($0) > 220) $0 = substr($0, 1, 217) "..."; printf "PROC=%s|%s|%s\n", $0, cpu, mem }' || ps -Ao pcpu=,pmem=,args= -r 2>/dev/null | head -n 5 | awk 'NF >= 3 { cpu=$1; mem=$2; $1=""; $2=""; sub(/^[[:space:]]+/, ""); gsub(/\|/, " "); if (length($0) > 220) $0 = substr($0, 1, 217) "..."; printf "PROC=%s|%s|%s\n", $0, cpu, mem }'
SUN_LINE=$(ps -eo args 2>/dev/null | grep -E '(^|/)(nodedeck-host|sunshine)( |$)' | grep -vE 'grep|python|sshd' | head -n 1 || true)
if [ -n "$SUN_LINE" ]; then
  printf 'SUNSHINE_RUNNING=1\n'
  SUN_CONF=$(printf '%s\n' "$SUN_LINE" | awk '{for(i=2;i<=NF;i++) if($i ~ /\.conf$/){print $i; exit}}')
  if [ -z "$SUN_CONF" ]; then
    for f in "$HOME/.config/nodedeck/host/host.conf" "$HOME/.config/nodedeck/host.conf" "$HOME/Library/Application Support/NodeDeck/host/host.conf" "$HOME/.config/sunshine/sunshine.conf" "/etc/sunshine/sunshine.conf"; do
      if [ -f "$f" ]; then SUN_CONF="$f"; break; fi
    done
  fi
  SUN_PORT=""
  if [ -n "$SUN_CONF" ] && [ -r "$SUN_CONF" ]; then
    SUN_PORT=$(awk -F= '/^[[:space:]]*port[[:space:]]*=/{gsub(/[^0-9]/,"",$2); print $2; exit}' "$SUN_CONF" 2>/dev/null || true)
  fi
  printf 'SUNSHINE_PORT=%s\n' "${SUN_PORT:-47989}"
else
  printf 'SUNSHINE_RUNNING=0\n'
fi
printf 'NODEDECK_END\n'
"""#

    func collectMetrics(
        host: String,
        port: Int = 22,
        username: String,
        password: String = "",
        privateKeyName: String? = nil,
        keyPassphrase: String = ""
    ) async -> HostMetricsSnapshot? {
        guard let res = try? await exec(
            host: host,
            port: port,
            username: username,
            password: password,
            privateKeyName: privateKeyName,
            keyPassphrase: keyPassphrase,
            command: "/bin/sh -s",
            stdinData: Data(Self.fullMetricsScript.utf8),
            timeoutSec: 12
        ), res.stdout.contains("NODEDECK_BEGIN") else {
            return nil
        }

        var snap = HostMetricsSnapshot()
        var gpus: [GPUInfo] = []
        var procs: [RemoteProcess] = []
        var slurmNodes: [SlurmNode] = []
        var hasSlurm = false

        func parseOptDouble(_ raw: String) -> Double? {
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty, t != "N/A", t != "[N/A]", !t.lowercased().contains("not supported") else { return nil }
            return Double(t)
        }

        for rawLine in res.stdout.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq])
            let val = String(line[line.index(after: eq)...])

            switch key {
            case "HOSTNAME": snap.hostname = val
            case "OS": snap.osSummary = val
            case "KERNEL": snap.kernel = val
            case "ARCH": snap.architecture = val
            case "HOME_DIR": snap.homeDir = val
            case "CPU_MODEL": snap.cpuModel = val
            case "CPU_CORES": snap.cpuCores = Int(val) ?? 0
            case "CPU_USAGE": snap.cpuPercent = Double(val)
            case "LOAD1": snap.load1 = Double(val) ?? 0
            case "LOAD5": snap.load5 = Double(val) ?? 0
            case "LOAD15": snap.load15 = Double(val) ?? 0
            case "UPTIME_SECONDS": snap.uptimeSeconds = UInt64(val) ?? 0
            case "MEM_TOTAL": snap.memTotalBytes = UInt64(val) ?? 0
            case "MEM_AVAILABLE": snap.memAvailableBytes = UInt64(val) ?? 0
            case "SWAP_TOTAL": snap.swapTotalBytes = UInt64(val) ?? 0
            case "SWAP_FREE": snap.swapFreeBytes = UInt64(val) ?? 0
            case "DISK_TOTAL": snap.diskTotalBytes = UInt64(val) ?? 0
            case "DISK_USED": snap.diskUsedBytes = UInt64(val) ?? 0
            case "DISK_AVAILABLE": snap.diskAvailableBytes = UInt64(val) ?? 0
            case "SUNSHINE_RUNNING": snap.sunshineRunning = (val == "1")
            case "SUNSHINE_PORT":
                if let p = Int(val), (1...65535).contains(p) { snap.sunshineDetectedPort = p }
            case "GPU":
                let parts = val.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
                if parts.count >= 5 {
                    let sleeping = parts.count >= 7 && parts[6].lowercased() == "suspended"
                    gpus.append(GPUInfo(
                        name: parts[0],
                        utilization: parseOptDouble(parts[1]),
                        memoryUsedMB: parseOptDouble(parts[2]),
                        memoryTotalMB: parseOptDouble(parts[3]),
                        temperatureC: parseOptDouble(parts[4]),
                        powerW: parts.count >= 6 ? parseOptDouble(parts[5]) : nil,
                        isSleeping: sleeping
                    ))
                }
            case "PROC":
                let parts = val.split(separator: "|", maxSplits: 2).map(String.init)
                if parts.count == 3 {
                    procs.append(RemoteProcess(
                        name: parts[0],
                        cpuPercent: Double(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0,
                        memoryPercent: Double(parts[2].trimmingCharacters(in: .whitespaces)) ?? 0
                    ))
                }
            case "SLURM":
                hasSlurm = (val == "1")
            case "SLURM_NODE":
                let p = val.split(separator: "|", omittingEmptySubsequences: false).map { String($0).trimmingCharacters(in: .whitespaces) }
                if p.count >= 6 {
                    let cpuParts = p[3].split(separator: "/").compactMap { Int($0) }
                    let allocC = cpuParts.count > 0 ? cpuParts[0] : 0
                    let idleC = cpuParts.count > 1 ? cpuParts[1] : 0
                    let otherC = cpuParts.count > 2 ? cpuParts[2] : 0
                    let totalC = cpuParts.count > 3 ? cpuParts[3] : (allocC + idleC + otherC)
                    slurmNodes.append(SlurmNode(
                        name: p[0],
                        partition: p[1].replacingOccurrences(of: "*", with: ""),
                        state: p[2],
                        allocatedCPUs: allocC,
                        idleCPUs: idleC,
                        otherCPUs: otherC,
                        totalCPUs: totalC,
                        memoryMB: UInt64(p[4]) ?? 0,
                        gres: p[5],
                        features: p.count > 6 ? p[6] : ""
                    ))
                }
            default:
                break
            }
        }
        snap.gpus = gpus
        snap.processes = procs
        if hasSlurm && !slurmNodes.isEmpty {
            snap.slurm = SlurmInfo(nodes: slurmNodes)
        }
        return snap
    }

    // MARK: - Remote Host Encoder Detection & Profile Reconcile (Linux / Multi-User / Hybrid GPU)

    func fetchRemoteHostEncoderStatus(
        sshHost: String,
        sshPort: Int,
        sshUser: String,
        sshPassword: String,
        privateKeyName: String?,
        keyPassphrase: String
    ) async throws -> RemoteHostEncoderStatus {
        let remotePy = """
        import glob, json, os, re, shlex, shutil, subprocess

        home = os.path.expanduser("~")
        uid = os.getuid()
        sc_env = os.environ.copy()
        sc_env.setdefault("XDG_RUNTIME_DIR", f"/run/user/{uid}")
        sc_env.setdefault("DBUS_SESSION_BUS_ADDRESS", f"unix:path=/run/user/{uid}/bus")

        # 1. Locate active config from running process first, then primary/legacy paths
        conf_path = ""
        try:
            ps_out = subprocess.run(["ps", "-eo", "args="], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True).stdout
            for line in ps_out.splitlines():
                if "python" in line or "grep" in line or "sshd" in line:
                    continue
                if re.search(r"(^|/)(nodedeck-host|sunshine)(\\s|$)", line):
                    toks = shlex.split(line)
                    for tok in toks[1:]:
                        if tok.endswith(".conf") and os.path.exists(os.path.expanduser(tok)):
                            conf_path = os.path.expanduser(tok)
                            break
                    if conf_path:
                        break
        except Exception:
            pass

        if not conf_path:
            for cand in [
                os.path.join(home, ".config/nodedeck/host.conf"),
                os.path.join(home, ".config/nodedeck/host/host.conf"),
                os.path.join(home, "Library/Application Support/NodeDeck/host/host.conf"),
                os.path.join(home, ".config/sunshine/sunshine.conf"),
                "/etc/sunshine/sunshine.conf",
            ]:
                if os.path.exists(cand):
                    conf_path = cand
                    break

        cfg = {}
        if conf_path and os.path.exists(conf_path):
            for raw in open(conf_path, "r", encoding="utf-8", errors="ignore"):
                ln = raw.strip()
                if not ln or ln.startswith("#") or "=" not in ln:
                    continue
                k, v = ln.split("=", 1)
                cfg[k.strip()] = v.strip()

        prof_json = {}
        prof_path = os.path.join(home, ".config/nodedeck/host-profile.json")
        if os.path.exists(prof_path):
            try:
                prof_json = json.load(open(prof_path, "r", encoding="utf-8"))
            except Exception:
                pass

        # 2. Detect session type & DRM render nodes
        sess_type = os.environ.get("XDG_SESSION_TYPE", "")
        if not sess_type and shutil.which("systemctl"):
            try:
                senv = subprocess.run(["systemctl", "--user", "show-environment"], env=sc_env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, timeout=2).stdout
                for ln in senv.splitlines():
                    if ln.startswith("XDG_SESSION_TYPE="):
                        sess_type = ln.split("=", 1)[1].strip()
                    elif not sess_type and ln.startswith("WAYLAND_DISPLAY="):
                        sess_type = "wayland"
            except Exception:
                pass
        if not sess_type:
            sess_type = "macos" if os.uname().sysname == "Darwin" else "x11"

        render_nodes = sorted(glob.glob("/dev/dri/renderD*"))

        # 3. Inspect active encoder from journalctl or log file
        active_enc = ""
        enc_warn = ""
        log_lines = []
        if shutil.which("journalctl"):
            try:
                inv = subprocess.run(["systemctl", "--user", "show", "-p", "InvocationID", "--value", "nodedeck-host.service"], env=sc_env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, timeout=2).stdout.strip()
                if inv:
                    log_lines = subprocess.run(["journalctl", "--user", f"_SYSTEMD_INVOCATION_ID={inv}", "--no-pager"], env=sc_env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, timeout=2).stdout.splitlines()
                if not log_lines:
                    log_lines = subprocess.run(["journalctl", "--user", "-u", "nodedeck-host.service", "-n", "200", "--no-pager"], env=sc_env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, timeout=2).stdout.splitlines()
            except Exception:
                pass
        if not log_lines:
            for lf in [
                os.path.join(home, ".config/nodedeck/nodedeck-host.log"),
                os.path.join(home, ".config/nodedeck/host/nodedeck-host.log"),
                os.path.join(home, "Library/Logs/nodedeck-host.log"),
            ]:
                if os.path.exists(lf):
                    try:
                        log_lines = open(lf, "r", encoding="utf-8", errors="ignore").read().splitlines()[-200:]
                        break
                    except Exception:
                        pass

        for ln in reversed(log_lines):
            if not active_enc and "Found H.264 encoder:" in ln:
                active_enc = ln.split("Found H.264 encoder:", 1)[1].strip()
            elif not active_enc and "Found HEVC encoder:" in ln:
                active_enc = ln.split("Found HEVC encoder:", 1)[1].strip()
            elif not enc_warn and ("Unable to find display or encoder" in ln or "Unable to initialize capture method" in ln):
                enc_warn = "encoder_or_capture_failed"
            if "Starting nodedeck-host.service" in ln:
                break

        out = {
            "conf_path": conf_path,
            "encoder": cfg.get("encoder") or "auto",
            "capture": cfg.get("capture") or "auto",
            "port": int(cfg["port"]) if cfg.get("port", "").isdigit() else 47989,
            "adapter_name": cfg.get("adapter_name") or "auto",
            "virtual_audio": bool(cfg.get("audio_sink")),
            "clipboard_sync": cfg.get("clipboard_sync", "enabled") != "disabled",
            "mode": prof_json.get("mode", "physicalDesktop"),
            "display": prof_json.get("display", ":99"),
            "session_type": sess_type,
            "active_encoder": active_enc,
            "encoder_warning": enc_warn,
            "render_nodes": render_nodes,
        }
        print(json.dumps(out))
        """

        let res = try await exec(
            host: sshHost,
            port: sshPort,
            username: sshUser,
            password: sshPassword,
            privateKeyName: privateKeyName,
            keyPassphrase: keyPassphrase,
            command: "python3 -",
            stdinData: Data(remotePy.utf8),
            timeoutSec: 12
        )
        guard res.exitCode == 0,
              let line = res.stdout.split(whereSeparator: \.isNewline).last,
              let data = String(line).data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SSHError.remoteCommandFailed(res.exitCode, res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        var st = RemoteHostEncoderStatus()
        st.confPath = (obj["conf_path"] as? String) ?? ""
        st.encoder = (obj["encoder"] as? String) ?? "auto"
        st.captureMethod = (obj["capture"] as? String) ?? "auto"
        st.port = (obj["port"] as? Int) ?? 47989
        st.adapterName = (obj["adapter_name"] as? String) ?? "auto"
        st.virtualAudioSink = (obj["virtual_audio"] as? Bool) ?? false
        st.clipboardSync = (obj["clipboard_sync"] as? Bool) ?? true
        if let m = obj["mode"] as? String, let parsedMode = LinuxHostDisplayMode(rawValue: m) {
            st.mode = parsedMode
        }
        st.display = (obj["display"] as? String) ?? ":99"
        st.sessionType = (obj["session_type"] as? String) ?? ""
        st.activeEncoder = (obj["active_encoder"] as? String) ?? ""
        st.encoderWarning = (obj["encoder_warning"] as? String) ?? ""
        st.renderNodes = (obj["render_nodes"] as? [String]) ?? []
        return st
    }

    func reconcileHostProfile(
        profile: LinuxHostProfile,
        sshHost: String,
        sshPort: Int,
        sshUser: String,
        sshPassword: String,
        privateKeyName: String?,
        keyPassphrase: String,
        force: Bool = true
    ) async throws -> HostProfileReconcileResult {
        let digest = profile.configDigest
        let profileJSON = (try? String(data: JSONEncoder().encode(profile), encoding: .utf8)) ?? "{}"
        let profileB64 = Data(profileJSON.utf8).base64EncodedString()

        let remotePy = """
        import base64, json, os, re, shlex, shutil, signal, subprocess, sys, time

        digest = "\(digest)"
        force = \(force ? "True" : "False")
        prof = json.loads(base64.b64decode("\(profileB64)").decode("utf-8"))

        home = os.path.expanduser("~")
        uid = os.getuid()
        nd_conf = os.path.join(home, ".config", "nodedeck")
        os.makedirs(nd_conf, exist_ok=True)

        sha_path = os.path.join(nd_conf, "host-profile.sha256")
        if not force and os.path.exists(sha_path):
            current = open(sha_path, "r", encoding="utf-8").read().strip()
            if current == digest:
                print("RESULT:UP_TO_DATE")
                sys.exit(0)

        # Find the active config path from running nodedeck-host/sunshine first so we never write to an unused file
        conf_path = ""
        running_pid = None
        running_cmdline = None
        try:
            ps_out = subprocess.run(["ps", "-eo", "pid=,uid=,args="], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True).stdout
            for line in ps_out.splitlines():
                parts = line.strip().split(None, 2)
                if len(parts) < 3:
                    continue
                pid_s, uid_s, cmd = parts
                if "python" in cmd or "grep" in cmd or "sshd" in cmd:
                    continue
                if re.search(r"(^|/)(nodedeck-host|sunshine)(\\s|$)", cmd):
                    running_pid = int(pid_s)
                    running_cmdline = cmd
                    for tok in shlex.split(cmd)[1:]:
                        if tok.endswith(".conf") and os.path.exists(os.path.expanduser(tok)):
                            conf_path = os.path.expanduser(tok)
                            break
                    break
        except Exception:
            pass

        primary_host_conf = os.path.join(nd_conf, "host.conf")
        legacy_host_conf = os.path.join(nd_conf, "host", "host.conf")
        if not conf_path:
            if os.path.exists(primary_host_conf) or not os.path.exists(legacy_host_conf):
                conf_path = primary_host_conf
            else:
                conf_path = legacy_host_conf

        host_conf_dir = os.path.dirname(conf_path) or nd_conf
        os.makedirs(host_conf_dir, exist_ok=True)
        default_state = os.path.join(host_conf_dir, "host_state.json" if host_conf_dir == nd_conf else "sunshine_state.json")

        # Preserve existing host.conf keys (pkey, cert, file_state, credentials_file, etc.)
        cfg = {}
        if os.path.exists(conf_path):
            for raw in open(conf_path, "r", encoding="utf-8", errors="ignore"):
                ln = raw.strip()
                if not ln or ln.startswith("#") or "=" not in ln:
                    continue
                k, v = ln.split("=", 1)
                cfg[k.strip()] = v.strip()

        for k, dv in [
            ("file_apps", os.path.join(host_conf_dir, "apps.json")),
            ("file_state", default_state),
            ("credentials_file", os.path.join(host_conf_dir, "credentials.json")),
            ("pkey", os.path.join(host_conf_dir, "host.key")),
            ("cert", os.path.join(host_conf_dir, "host.cert")),
        ]:
            if k not in cfg or re.match(r"^/bin/(ba|z|da)?sh/", cfg.get(k, "")):
                cfg[k] = dv

        mode = prof.get("mode", "physicalDesktop")
        display = (prof.get("display") or ":99").strip() or ":99"
        base_port = int(prof.get("basePort", 47989))
        encoder = (prof.get("encoder") or "auto").strip()
        capture = (prof.get("captureMethod") or "auto").strip()
        cuda_idx = (prof.get("cudaDeviceIndex") or "").strip()
        render_node = (prof.get("drmRenderNode") or "").strip()
        virtual_audio = bool(prof.get("virtualAudioSink", False))
        clipboard = bool(prof.get("clipboardSync", True))
        alias = prof.get("hostAlias") or "NodeDeck"

        cfg["sunshine_name"] = alias
        cfg["port"] = str(base_port)
        cfg["clipboard_sync"] = "enabled" if clipboard else "disabled"
        cfg["upnp"] = "disabled"

        if encoder and encoder != "auto":
            cfg["encoder"] = encoder
        else:
            cfg.pop("encoder", None)

        if capture and capture != "auto":
            cfg["capture"] = capture
        elif mode == "isolatedVirtualDesktop":
            cfg["capture"] = "x11"
        else:
            cfg.pop("capture", None)

        if render_node and render_node != "auto":
            cfg["adapter_name"] = render_node
        else:
            cfg.pop("adapter_name", None)

        if virtual_audio:
            cfg["audio_sink"] = "sunshine_virtual_sink"
        else:
            cfg.pop("audio_sink", None)

        with open(conf_path, "w", encoding="utf-8") as f:
            f.write("\\n".join(f"{k} = {v}" for k, v in cfg.items()) + "\\n")

        # Update systemd user unit if isolated virtual desktop is explicitly requested
        sc_env = os.environ.copy()
        sc_env.setdefault("XDG_RUNTIME_DIR", f"/run/user/{uid}")
        sc_env.setdefault("DBUS_SESSION_BUS_ADDRESS", f"unix:path=/run/user/{uid}/bus")

        host_bin = None
        for cand in [
            "/opt/nodedeck/host/bin/nodedeck-host",
            os.path.join(home, ".local/share/nodedeck/host/bin/nodedeck-host"),
            "/opt/foundation-sunshine/bin/sunshine",
            "/usr/bin/sunshine",
        ]:
            if os.path.isfile(cand) and os.access(cand, os.X_OK):
                host_bin = cand
                break

        restarted = False
        if shutil.which("systemctl"):
            if mode == "isolatedVirtualDesktop" and host_bin:
                unit_dir = os.path.join(home, ".config/systemd/user")
                os.makedirs(unit_dir, exist_ok=True)
                env_lines = [
                    f"Environment=DISPLAY={display}",
                    f"Environment=XAUTHORITY={os.path.join(home, '.Xauthority')}",
                    f"Environment=PULSE_SERVER=unix:/run/user/{uid}/pulse/native",
                ]
                if cuda_idx:
                    env_lines.append(f"Environment=CUDA_VISIBLE_DEVICES={cuda_idx}")
                unit_content = "\\n".join([
                    "[Unit]",
                    f"Description=NodeDeck Integrated Remote Desktop Host ({alias})",
                    "After=graphical-session.target pipewire-pulse.service",
                    "",
                    "[Service]",
                    "Type=simple",
                    *env_lines,
                    f"ExecStart={host_bin} {conf_path}",
                    "Restart=always",
                    "RestartSec=3",
                    "",
                    "[Install]",
                    "WantedBy=default.target",
                    "",
                ])
                with open(os.path.join(unit_dir, "nodedeck-host.service"), "w", encoding="utf-8") as f:
                    f.write(unit_content)
                subprocess.run(["systemctl", "--user", "daemon-reload"], env=sc_env, check=False)

            for svc in ["nodedeck-host", "foundation-sunshine", "sunshine"]:
                if subprocess.run(["systemctl", "--user", "is-active", "--quiet", svc], env=sc_env).returncode == 0:
                    r = subprocess.run(["systemctl", "--user", "restart", svc], env=sc_env, check=False)
                    restarted = (r.returncode == 0)
                    break
            if not restarted and not running_pid:
                r = subprocess.run(["systemctl", "--user", "enable", "--now", "nodedeck-host.service"], env=sc_env, check=False)
                restarted = (r.returncode == 0)

        if not restarted and running_pid and running_cmdline:
            try:
                os.kill(running_pid, signal.SIGTERM)
                time.sleep(1.0)
                chk = subprocess.run(["ps", "-eo", "args="], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True).stdout
                if not any(re.search(r"(^|/)(nodedeck-host|sunshine)(\\s|$)", ln) and "python" not in ln for ln in chk.splitlines()):
                    run_env = sc_env.copy()
                    run_env.setdefault("DISPLAY", ":0")
                    subprocess.Popen(running_cmdline, shell=True, env=run_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
                restarted = True
            except Exception:
                pass

        with open(os.path.join(nd_conf, "host-profile.json"), "w", encoding="utf-8") as f:
            json.dump(prof, f, indent=2)
        with open(sha_path, "w", encoding="utf-8") as f:
            f.write(digest + "\\n")

        # Wait briefly and verify which encoder initialized in journalctl
        active_enc = ""
        enc_warn = ""
        if restarted:
            time.sleep(2.2)
            if shutil.which("journalctl"):
                try:
                    inv = subprocess.run(["systemctl", "--user", "show", "-p", "InvocationID", "--value", "nodedeck-host.service"], env=sc_env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, timeout=2).stdout.strip()
                    logs = subprocess.run(["journalctl", "--user", f"_SYSTEMD_INVOCATION_ID={inv}" if inv else "-u", "nodedeck-host.service", "--no-pager"] if not inv else ["journalctl", "--user", f"_SYSTEMD_INVOCATION_ID={inv}", "--no-pager"], env=sc_env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, timeout=2).stdout.splitlines()
                    for ln in reversed(logs):
                        if not active_enc and "Found H.264 encoder:" in ln:
                            active_enc = ln.split("Found H.264 encoder:", 1)[1].strip()
                        elif not active_enc and "Found HEVC encoder:" in ln:
                            active_enc = ln.split("Found HEVC encoder:", 1)[1].strip()
                        elif not enc_warn and ("Unable to find display or encoder" in ln or "Unable to initialize capture method" in ln):
                            enc_warn = "encoder_or_capture_failed"
                except Exception:
                    pass

        print("RESULT_JSON:" + json.dumps({"restarted": restarted, "active_encoder": active_enc, "encoder_warning": enc_warn}))
        """

        let res = try await exec(
            host: sshHost,
            port: sshPort,
            username: sshUser,
            password: sshPassword,
            privateKeyName: privateKeyName,
            keyPassphrase: keyPassphrase,
            command: "python3 -",
            stdinData: Data(remotePy.utf8),
            timeoutSec: 25
        )
        guard res.exitCode == 0 else {
            let err = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw SSHError.remoteCommandFailed(res.exitCode, err)
        }
        if res.stdout.contains("RESULT:UP_TO_DATE") {
            return .upToDate
        }
        if let jsonLine = res.stdout.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix("RESULT_JSON:") }),
           let data = String(jsonLine.dropFirst(12)).data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let restarted = (obj["restarted"] as? Bool) ?? false
            let activeEnc = (obj["active_encoder"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let warn = (obj["encoder_warning"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return .updated(restarted: restarted, activeEncoder: activeEnc, encoderWarning: warn)
        }
        return .updated(restarted: true, activeEncoder: nil, encoderWarning: nil)
    }

    // MARK: - Bidirectional SSH Clipboard Sync (1:1 macOS ClipboardSyncManager Parity)

    static let maxClipboardBytes = 256 * 1024

    private static func displayDetectionPrologue(displayHint: String) -> String {
        let safeHint = displayHint.filter { ":0123456789.".contains($0) }
        return """
        export LC_ALL="${LC_ALL:-C.UTF-8}"
        DISP='\(safeHint)'
        XAUTH=''
        WDISP=''
        XRDIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
        [ -d "$XRDIR" ] && export XDG_RUNTIME_DIR="$XRDIR"
        if [ -z "$DISP" ] && [ -f "$HOME/.config/nodedeck/host-profile.json" ]; then
          DISP=$(python3 -c 'import json,os; d=json.load(open(os.path.expanduser("~/.config/nodedeck/host-profile.json"))); print(d.get("display","") if d.get("mode")=="isolatedVirtualDesktop" else "")' 2>/dev/null)
        fi
        if [ -n "$DISP" ]; then
          dnum="${DISP#:}"; dnum="${dnum%%.*}"
          [ -S "/tmp/.X11-unix/X$dnum" ] || DISP=''
        fi
        if command -v systemctl >/dev/null 2>&1; then
          sysenv=$(systemctl --user show-environment 2>/dev/null)
          sys_disp=$(printf '%s\\n' "$sysenv" | sed -n 's/^DISPLAY=//p' | head -n1)
          sys_xauth=$(printf '%s\\n' "$sysenv" | sed -n 's/^XAUTHORITY=//p' | head -n1)
          sys_wdisp=$(printf '%s\\n' "$sysenv" | sed -n 's/^WAYLAND_DISPLAY=//p' | head -n1)
          if [ -z "$DISP" ] && [ -n "$sys_disp" ]; then
            DISP="$sys_disp"; XAUTH="$sys_xauth"; WDISP="$sys_wdisp"
          elif [ -n "$DISP" ] && [ "$DISP" = "$sys_disp" ]; then
            XAUTH="$sys_xauth"; WDISP="$sys_wdisp"
          fi
        fi
        if [ -z "$DISP" ] || [ -z "$XAUTH" ]; then
          for pid in $(pgrep -u "$(id -u)" -f "nodedeck-host|sunshine|gnome-session|xfce4-session|plasmashell|mate-session|cinnamon|openbox|i3|sway|hyprland" 2>/dev/null); do
            [ -r "/proc/$pid/environ" ] || continue
            envdata=$(tr '\\0' '\\n' < "/proc/$pid/environ" 2>/dev/null) || continue
            p_disp=$(printf '%s\\n' "$envdata" | sed -n 's/^DISPLAY=//p' | head -n1)
            p_xauth=$(printf '%s\\n' "$envdata" | sed -n 's/^XAUTHORITY=//p' | head -n1)
            p_wdisp=$(printf '%s\\n' "$envdata" | sed -n 's/^WAYLAND_DISPLAY=//p' | head -n1)
            if [ -z "$DISP" ] && [ -n "$p_disp" ]; then
              DISP="$p_disp"; XAUTH="$p_xauth"; WDISP="$p_wdisp"; break
            elif [ -n "$DISP" ] && [ "$DISP" = "$p_disp" ] && [ -n "$p_xauth" ]; then
              XAUTH="$p_xauth"; [ -z "$WDISP" ] && WDISP="$p_wdisp"; break
            fi
          done
        fi
        [ -z "$XAUTH" ] && [ -f "$HOME/.Xauthority" ] && XAUTH="$HOME/.Xauthority"
        DISP="${DISP:-:0}"
        export DISPLAY="$DISP"
        [ -n "$XAUTH" ] && export XAUTHORITY="$XAUTH"
        [ -n "$WDISP" ] && export WAYLAND_DISPLAY="$WDISP"
        """
    }

    func pushClipboard(
        text: String,
        host: String,
        port: Int,
        username: String,
        password: String,
        privateKeyName: String?,
        keyPassphrase: String,
        preferredDisplay: String = ""
    ) async throws {
        let data = Data(text.utf8)
        guard data.count <= Self.maxClipboardBytes else {
            throw SSHError.authOrTransportFailed("剪贴板文本超过 256 KB 限制。")
        }
        let script = """
        if command -v pbcopy >/dev/null 2>&1; then
          pbcopy
          exit $?
        fi
        \(Self.displayDetectionPrologue(displayHint: preferredDisplay))
        if [ -n "${WAYLAND_DISPLAY:-}" ] && command -v wl-copy >/dev/null 2>&1; then
          wl-copy >/dev/null 2>&1
        elif command -v xclip >/dev/null 2>&1; then
          xclip -selection clipboard -in >/dev/null 2>&1
        elif command -v xsel >/dev/null 2>&1; then
          xsel --clipboard --input >/dev/null 2>&1
        else
          echo "No clipboard tool found (install xclip, xsel, or wl-clipboard)" >&2
          exit 127
        fi
        """
        let res = try await exec(
            host: host,
            port: port,
            username: username,
            password: password,
            privateKeyName: privateKeyName,
            keyPassphrase: keyPassphrase,
            command: "/bin/sh -c '\(script.replacingOccurrences(of: "'", with: "'\\''"))'",
            stdinData: data,
            timeoutSec: 6
        )
        guard res.exitCode == 0 else {
            throw SSHError.remoteCommandFailed(res.exitCode, res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    func pullClipboard(
        host: String,
        port: Int,
        username: String,
        password: String,
        privateKeyName: String?,
        keyPassphrase: String,
        preferredDisplay: String = ""
    ) async throws -> String {
        let script = """
        if command -v pbpaste >/dev/null 2>&1; then
          pbpaste
          exit $?
        fi
        \(Self.displayDetectionPrologue(displayHint: preferredDisplay))
        if [ -n "${WAYLAND_DISPLAY:-}" ] && command -v wl-paste >/dev/null 2>&1; then
          wl-paste --no-newline 2>/dev/null
        elif command -v xclip >/dev/null 2>&1; then
          xclip -selection clipboard -out 2>/dev/null
        elif command -v xsel >/dev/null 2>&1; then
          xsel --clipboard --output 2>/dev/null
        else
          echo "No clipboard tool found (install xclip, xsel, or wl-clipboard)" >&2
          exit 127
        fi
        """
        let res = try await exec(
            host: host,
            port: port,
            username: username,
            password: password,
            privateKeyName: privateKeyName,
            keyPassphrase: keyPassphrase,
            command: "/bin/sh -c '\(script.replacingOccurrences(of: "'", with: "'\\''"))'",
            timeoutSec: 6
        )
        guard res.exitCode == 0 else {
            throw SSHError.remoteCommandFailed(res.exitCode, res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return res.stdout
    }

    // MARK: - Privacy Screen (Remote Display DPMS Off/On)

    func setPrivacyScreen(
        enabled: Bool,
        host: String,
        port: Int,
        username: String,
        password: String,
        privateKeyName: String?,
        keyPassphrase: String
    ) async -> Bool {
        let linuxCmd = enabled
            ? "if command -v brightnessctl >/dev/null 2>&1; then brightnessctl -s >/dev/null 2>&1 && brightnessctl set 0 >/dev/null 2>&1; else exit 2; fi"
            : "if command -v brightnessctl >/dev/null 2>&1; then brightnessctl -r >/dev/null 2>&1; else exit 2; fi"
        let res = try? await exec(
            host: host,
            port: port,
            username: username,
            password: password,
            privateKeyName: privateKeyName,
            keyPassphrase: keyPassphrase,
            command: linuxCmd,
            timeoutSec: 6
        )
        return res?.exitCode == 0
    }

    // MARK: - Local TCP Port Forwarding (-L)

    func startPortForward(
        config: SSHPortForwardConfig,
        sshHost: String,
        sshPort: Int,
        username: String,
        password: String,
        privateKeyName: String?,
        keyPassphrase: String
    ) async throws {
        stopPortForward(id: config.id)
        let resolved = resolveKeyPaths(privateKeyName: privateKeyName)
        let privPath = resolved.privPath
        let pubPath = resolved.pubPath

        let handle: NDSshForwardHandle = try await Task.detached(priority: .userInitiated) {
            var errPtr: UnsafeMutablePointer<CChar>? = nil
            let h: NDSshForwardHandle? = sshHost.withCString { cHost in
                username.withCString { cUser in
                    password.withCString { cPass in
                        privPath.withCString { cPriv in
                            pubPath.withCString { cPub in
                                keyPassphrase.withCString { cPhrase in
                                    config.remoteHost.withCString { cRemHost in
                                        nd_ssh_forward_start(
                                            cHost, Int32(sshPort), cUser, cPass, cPriv, cPub, cPhrase,
                                            Int32(config.localPort), cRemHost, Int32(config.remotePort),
                                            &errPtr
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            }
            guard let h else {
                let msg = errPtr.map { String(cString: $0) } ?? "Failed to start port forward."
                if let errPtr { nd_ssh_free(errPtr) }
                throw SSHError.authOrTransportFailed(msg)
            }
            return h
        }.value

        lock.lock()
        activeForwards[config.id] = handle
        lock.unlock()
    }

    func stopPortForward(id: UUID) {
        lock.lock()
        let h = activeForwards.removeValue(forKey: id)
        lock.unlock()
        if let h {
            Task.detached(priority: .utility) {
                nd_ssh_forward_stop(h)
            }
        }
    }

    func isForwardActive(id: UUID) -> Bool {
        lock.lock()
        let h = activeForwards[id]
        lock.unlock()
        guard let h else { return false }
        return nd_ssh_forward_is_running(h) == 1
    }

    func activeForwardIds() -> Set<UUID> {
        lock.lock()
        let snapshot = activeForwards
        lock.unlock()
        var out = Set<UUID>()
        for (id, h) in snapshot {
            if nd_ssh_forward_is_running(h) == 1 {
                out.insert(id)
            }
        }
        return out
    }

    // MARK: - SFTP Operations

    func sftpList(
        host: String,
        port: Int,
        username: String,
        password: String,
        privateKeyName: String?,
        keyPassphrase: String,
        remotePath: String
    ) async throws -> (resolvedPath: String, entries: [SFTPEntry]) {
        let resolved = resolveKeyPaths(privateKeyName: privateKeyName)
        let privPath = resolved.privPath
        let pubPath = resolved.pubPath

        return try await Task.detached(priority: .userInitiated) {
            var jsonPtr: UnsafeMutablePointer<CChar>? = nil
            var errPtr: UnsafeMutablePointer<CChar>? = nil
            let rc: Int32 = host.withCString { cHost in
                username.withCString { cUser in
                    password.withCString { cPass in
                        privPath.withCString { cPriv in
                            pubPath.withCString { cPub in
                                keyPassphrase.withCString { cPhrase in
                                    remotePath.withCString { cPath in
                                        nd_ssh_sftp_list(cHost, Int32(port), cUser, cPass, cPriv, cPub, cPhrase, cPath, &jsonPtr, &errPtr)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            let jsonStr = jsonPtr.map { String(cString: $0) }
            let errStr = errPtr.map { String(cString: $0) } ?? ""
            if let jsonPtr { nd_ssh_free(jsonPtr) }
            if let errPtr { nd_ssh_free(errPtr) }
            guard rc == 0, let jsonStr, let data = jsonStr.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw SSHError.authOrTransportFailed(errStr.isEmpty ? "SFTP list failed." : errStr)
            }
            let dirPath = (obj["path"] as? String) ?? remotePath
            let rawEntries = (obj["entries"] as? [[String: Any]]) ?? []
            let entries: [SFTPEntry] = rawEntries.compactMap { item in
                guard let name = item["name"] as? String else { return nil }
                let isDir = (item["is_dir"] as? Bool) ?? false
                let size = (item["size"] as? NSNumber)?.uint64Value ?? 0
                let mtime = (item["mtime"] as? NSNumber)?.uint64Value ?? 0
                let perms = (item["perms"] as? NSNumber)?.uint32Value ?? 0
                let full = dirPath.hasSuffix("/") ? "\(dirPath)\(name)" : "\(dirPath)/\(name)"
                return SFTPEntry(name: name, path: full, isDir: isDir, size: size, mtime: mtime, perms: perms)
            }.sorted { a, b in
                if a.isDir != b.isDir { return a.isDir }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            return (dirPath, entries)
        }.value
    }

    func sftpDownload(
        host: String,
        port: Int,
        username: String,
        password: String,
        privateKeyName: String?,
        keyPassphrase: String,
        remotePath: String,
        localURL: URL
    ) async throws {
        let resolved = resolveKeyPaths(privateKeyName: privateKeyName)
        let privPath = resolved.privPath
        let pubPath = resolved.pubPath
        let localPath = localURL.path

        try await Task.detached(priority: .userInitiated) {
            var errPtr: UnsafeMutablePointer<CChar>? = nil
            let rc: Int32 = host.withCString { cHost in
                username.withCString { cUser in
                    password.withCString { cPass in
                        privPath.withCString { cPriv in
                            pubPath.withCString { cPub in
                                keyPassphrase.withCString { cPhrase in
                                    remotePath.withCString { cRem in
                                        localPath.withCString { cLoc in
                                            nd_ssh_sftp_download(cHost, Int32(port), cUser, cPass, cPriv, cPub, cPhrase, cRem, cLoc, &errPtr)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            let errStr = errPtr.map { String(cString: $0) } ?? ""
            if let errPtr { nd_ssh_free(errPtr) }
            if rc != 0 {
                throw SSHError.authOrTransportFailed(errStr.isEmpty ? "Download failed." : errStr)
            }
        }.value
    }

    func sftpUpload(
        host: String,
        port: Int,
        username: String,
        password: String,
        privateKeyName: String?,
        keyPassphrase: String,
        localURL: URL,
        remotePath: String
    ) async throws {
        let resolved = resolveKeyPaths(privateKeyName: privateKeyName)
        let privPath = resolved.privPath
        let pubPath = resolved.pubPath
        let localPath = localURL.path

        try await Task.detached(priority: .userInitiated) {
            var errPtr: UnsafeMutablePointer<CChar>? = nil
            let rc: Int32 = host.withCString { cHost in
                username.withCString { cUser in
                    password.withCString { cPass in
                        privPath.withCString { cPriv in
                            pubPath.withCString { cPub in
                                keyPassphrase.withCString { cPhrase in
                                    localPath.withCString { cLoc in
                                        remotePath.withCString { cRem in
                                            nd_ssh_sftp_upload(cHost, Int32(port), cUser, cPass, cPriv, cPub, cPhrase, cLoc, cRem, &errPtr)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            let errStr = errPtr.map { String(cString: $0) } ?? ""
            if let errPtr { nd_ssh_free(errPtr) }
            if rc != 0 {
                throw SSHError.authOrTransportFailed(errStr.isEmpty ? "Upload failed." : errStr)
            }
        }.value
    }

    func sftpMkdir(
        host: String,
        port: Int,
        username: String,
        password: String,
        privateKeyName: String?,
        keyPassphrase: String,
        remotePath: String
    ) async throws {
        let resolved = resolveKeyPaths(privateKeyName: privateKeyName)
        let privPath = resolved.privPath
        let pubPath = resolved.pubPath
        try await Task.detached(priority: .userInitiated) {
            var errPtr: UnsafeMutablePointer<CChar>? = nil
            let rc: Int32 = host.withCString { cHost in
                username.withCString { cUser in
                    password.withCString { cPass in
                        privPath.withCString { cPriv in
                            pubPath.withCString { cPub in
                                keyPassphrase.withCString { cPhrase in
                                    remotePath.withCString { cRem in
                                        nd_ssh_sftp_mkdir(cHost, Int32(port), cUser, cPass, cPriv, cPub, cPhrase, cRem, &errPtr)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            let errStr = errPtr.map { String(cString: $0) } ?? ""
            if let errPtr { nd_ssh_free(errPtr) }
            if rc != 0 { throw SSHError.authOrTransportFailed(errStr.isEmpty ? "mkdir failed." : errStr) }
        }.value
    }

    func sftpDelete(
        host: String,
        port: Int,
        username: String,
        password: String,
        privateKeyName: String?,
        keyPassphrase: String,
        remotePath: String,
        isDir: Bool
    ) async throws {
        let resolved = resolveKeyPaths(privateKeyName: privateKeyName)
        let privPath = resolved.privPath
        let pubPath = resolved.pubPath
        try await Task.detached(priority: .userInitiated) {
            var errPtr: UnsafeMutablePointer<CChar>? = nil
            let rc: Int32 = host.withCString { cHost in
                username.withCString { cUser in
                    password.withCString { cPass in
                        privPath.withCString { cPriv in
                            pubPath.withCString { cPub in
                                keyPassphrase.withCString { cPhrase in
                                    remotePath.withCString { cRem in
                                        nd_ssh_sftp_delete(cHost, Int32(port), cUser, cPass, cPriv, cPub, cPhrase, cRem, isDir ? 1 : 0, &errPtr)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            let errStr = errPtr.map { String(cString: $0) } ?? ""
            if let errPtr { nd_ssh_free(errPtr) }
            if rc != 0 { throw SSHError.authOrTransportFailed(errStr.isEmpty ? "Delete failed." : errStr) }
        }.value
    }

    // MARK: - Zero-PIN Sunshine Pairing via SSH (Process-Aware)

    func pairSunshineViaSSH(
        sshHost: String,
        sshPort: Int,
        sshUser: String,
        sshPassword: String,
        sudoPassword: String,
        privateKeyName: String? = nil,
        keyPassphrase: String = "",
        fallbackHttpPort: Int = 47989,
        deviceName: String
    ) async throws -> (detectedPort: Int, restarted: Bool) {
        let (certPEM, uniqueId) = try SunshineClient.shared.getClientIdentitySummary()
        let certB64 = Data(certPEM.utf8).base64EncodedString()
        let sudoB64 = Data(sudoPassword.utf8).base64EncodedString()
        let sshPub = (try? ensureKeyPair(deviceName: deviceName).publicKey) ?? ""
        let sshPubB64 = Data(sshPub.utf8).base64EncodedString()
        let safeDevice = "NodeDeck-\(deviceName)"
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "'", with: "")

        let remotePy = """
        import base64, json, os, re, shlex, shutil, signal, subprocess, sys, time, uuid

        pwd = base64.b64decode("\(sudoB64)").decode("utf-8", errors="ignore")
        cert_pem = base64.b64decode("\(certB64)").decode("utf-8")
        ssh_pub = base64.b64decode("\(sshPubB64)").decode("utf-8", errors="ignore").strip()
        client_name = "\(safeDevice)"
        client_uid = "\(uniqueId)"

        if ssh_pub:
            try:
                ssh_dir = os.path.expanduser("~/.ssh")
                os.makedirs(ssh_dir, mode=0o700, exist_ok=True)
                auth_path = os.path.join(ssh_dir, "authorized_keys")
                existing = open(auth_path, "r", encoding="utf-8", errors="ignore").read().splitlines() if os.path.exists(auth_path) else []
                if ssh_pub not in existing:
                    with open(auth_path, "a", encoding="utf-8") as af:
                        if existing and not open(auth_path, "rb").read().endswith(b"\\n"):
                            af.write("\\n")
                        af.write(ssh_pub + "\\n")
                    os.chmod(auth_path, 0o600)
            except Exception:
                pass

        if pwd:
            p = subprocess.run(["sudo", "-S", "-k", "-v"], input=(pwd + "\\n").encode(), stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            if p.returncode != 0:
                print("ERR:SUDO_AUTH_FAILED", file=sys.stderr)
                sys.exit(11)

        running_pid = None
        running_cmdline = None
        running_conf = None
        try:
            ps_out = subprocess.run(["ps", "-eo", "pid=,uid=,args="], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True).stdout
            my_uid = str(os.getuid())
            matched = []
            for line in ps_out.splitlines():
                parts = line.strip().split(None, 2)
                if len(parts) < 3:
                    continue
                pid_s, uid_s, cmd = parts
                if "python" in cmd or "grep" in cmd or "sshd" in cmd:
                    continue
                if re.search(r"(^|/)(nodedeck-host|sunshine)(\\s|$)", cmd):
                    matched.append((uid_s == my_uid, int(pid_s), cmd))
            matched.sort(key=lambda x: (not x[0], x[1]))
            if matched:
                _, running_pid, running_cmdline = matched[0]
                try:
                    toks = shlex.split(running_cmdline)
                except Exception:
                    toks = running_cmdline.split()
                for tok in toks[1:]:
                    if tok.endswith(".conf") and os.path.exists(os.path.expanduser(tok)):
                        running_conf = os.path.expanduser(tok)
                        break
        except Exception:
            pass

        candidates = [
            (os.path.expanduser("~/.config/nodedeck/host"), "host.conf", "sunshine_state.json"),
            (os.path.expanduser("~/.config/nodedeck"), "host.conf", "host_state.json"),
            (os.path.expanduser("~/Library/Application Support/NodeDeck/host"), "host.conf", "host_state.json"),
            (os.path.expanduser("~/.config/sunshine"), "sunshine.conf", "sunshine_state.json"),
        ]
        if running_conf:
            conf_dir = os.path.dirname(running_conf) or "."
            conf_name = os.path.basename(running_conf)
            default_state = "host_state.json" if conf_name == "host.conf" else "sunshine_state.json"
        else:
            conf_dir, conf_name, default_state = candidates[1]
            for c_dir, c_name, d_state in candidates:
                if os.path.exists(os.path.join(c_dir, c_name)):
                    conf_dir, conf_name, default_state = c_dir, c_name, d_state
                    break
            else:
                if not os.path.exists("/opt/nodedeck/host/bin/nodedeck-host") and not os.path.exists(os.path.expanduser("~/Library/Application Support/NodeDeck")):
                    conf_dir, conf_name, default_state = candidates[3]

        os.makedirs(conf_dir, exist_ok=True)
        conf_path = os.path.join(conf_dir, conf_name)
        state_path = os.path.join(conf_dir, default_state)

        detected_port = \(fallbackHttpPort)
        if os.path.exists(conf_path):
            txt = open(conf_path, "r", encoding="utf-8", errors="ignore").read()
            m = re.search(r"^\\s*port\\s*=\\s*(\\d+)", txt, re.M)
            if m:
                detected_port = int(m.group(1))
            ms = re.search(r"^\\s*file_state\\s*=\\s*(.+)$", txt, re.M)
            if ms:
                raw_st = ms.group(1).strip().replace("$HOME", os.path.expanduser("~"))
                if not re.match(r"^/bin/(ba|z|da)?sh/", raw_st):
                    state_path = raw_st if os.path.isabs(raw_st) else os.path.join(conf_dir, raw_st)
        os.makedirs(os.path.dirname(state_path), exist_ok=True)

        state = {}
        if os.path.exists(state_path):
            try:
                state = json.load(open(state_path, "r", encoding="utf-8"))
            except Exception:
                state = {}

        root = state.setdefault("root", {})
        if not root.get("uniqueid"):
            root["uniqueid"] = str(uuid.uuid4()).upper()
        devices = root.setdefault("named_devices", [])
        devices = [d for d in devices if d.get("cert") != cert_pem and d.get("name") != client_name]
        devices.append({
            "name": client_name,
            "uuid": str(uuid.uuid5(uuid.NAMESPACE_DNS, "nodedeck-" + client_uid)).upper(),
            "cert": cert_pem
        })
        root["named_devices"] = devices

        with open(state_path, "w", encoding="utf-8") as f:
            json.dump(state, f, indent=2)

        restarted = False
        uid = os.getuid()
        sc_env = os.environ.copy()
        sc_env.setdefault("XDG_RUNTIME_DIR", f"/run/user/{uid}")
        sc_env.setdefault("DBUS_SESSION_BUS_ADDRESS", f"unix:path=/run/user/{uid}/bus")

        if shutil.which("systemctl"):
            for svc in ["nodedeck-host", "foundation-sunshine", "sunshine"]:
                if subprocess.run(["systemctl", "--user", "is-active", "--quiet", svc], env=sc_env).returncode == 0:
                    subprocess.run(["systemctl", "--user", "restart", svc], env=sc_env, check=False)
                    restarted = True
                    break
            if not restarted:
                for svc in ["sunshine", "nodedeck-host"]:
                    if subprocess.run(["systemctl", "is-active", "--quiet", svc]).returncode == 0:
                        if pwd:
                            subprocess.run(["sudo", "-S", "systemctl", "restart", svc], input=(pwd + "\\n").encode(), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
                            restarted = True
                        elif subprocess.run(["sudo", "-n", "systemctl", "restart", svc], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0:
                            restarted = True
                        break
            if not restarted and not running_pid:
                for svc in ["nodedeck-host", "sunshine"]:
                    if subprocess.run(["systemctl", "--user", "start", svc], env=sc_env).returncode == 0:
                        restarted = True
                        break

        if not restarted and running_pid and running_cmdline:
            try:
                os.kill(running_pid, signal.SIGTERM)
                time.sleep(1.2)
                chk = subprocess.run(["ps", "-eo", "args="], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True).stdout
                still_up = any(re.search(r"(^|/)(nodedeck-host|sunshine)(\\s|$)", ln) and "python" not in ln for ln in chk.splitlines())
                if not still_up:
                    run_env = sc_env.copy()
                    run_env.setdefault("DISPLAY", ":0")
                    subprocess.Popen(running_cmdline, shell=True, env=run_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
                restarted = True
            except Exception:
                pass

        print(f"OK:{detected_port}:{int(restarted)}")
        """

        let res = try await exec(
            host: sshHost,
            port: sshPort,
            username: sshUser,
            password: sshPassword,
            privateKeyName: privateKeyName,
            keyPassphrase: keyPassphrase,
            command: "python3 -",
            stdinData: Data(remotePy.utf8),
            timeoutSec: 25
        )

        if res.exitCode != 0 {
            if res.stderr.contains("ERR:SUDO_AUTH_FAILED") {
                throw SunshineError.pairingFailed("远端主机 sudo 密码校验失败，请检查密码。")
            }
            let msg = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw SunshineError.pairingFailed(msg.isEmpty ? "SSH 自动注入配对证书失败 (exit \(res.exitCode))" : msg)
        }

        var detectedPort = fallbackHttpPort
        var restarted = false
        if let okLine = res.stdout.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix("OK:") }) {
            let parts = okLine.split(separator: ":")
            if parts.count >= 2, let p = Int(parts[1]) {
                detectedPort = p
            }
            if parts.count >= 3 {
                restarted = parts[2] == "1"
            }
        }
        return (detectedPort, restarted)
    }
}
