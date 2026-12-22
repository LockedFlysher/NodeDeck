import Darwin
import Foundation

public enum RemoteMetricsCollector {
    private static var controlSocketDirectory: String {
        "/tmp/ndmux-\(getuid())"
    }

    private static var controlPathTemplate: String {
        "\(controlSocketDirectory)/%C"
    }

    private static func ensureControlDirectory() {
        let dir = controlSocketDirectory
        var isDir: ObjCBool = false
        if !FileManager.default.fileExists(atPath: dir, isDirectory: &isDir) || !isDir.boolValue {
            try? FileManager.default.createDirectory(
                atPath: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
    }

    private static func evictMuxSocket(for host: SSHHost) {
        let (connOpts, dest) = host.sshConnectionArguments(forSCP: false)
        var args = [
            "-O", "exit",
            "-o", "ControlPath=\(controlPathTemplate)"
        ]
        args.append(contentsOf: connOpts)
        args.append(dest)
        _ = ProcessRunner.run(
            executable: "/usr/bin/ssh",
            arguments: args,
            timeout: 2
        )
    }

    private static func measureTcpRttMs(host: String, port: Int, timeoutMs: Int32 = 2500) -> Double? {
        guard !host.isEmpty else { return nil }
        var hints = addrinfo(
            ai_flags: 0,
            ai_family: AF_UNSPEC,
            ai_socktype: SOCK_STREAM,
            ai_protocol: IPPROTO_TCP,
            ai_addrlen: 0,
            ai_canonname: nil,
            ai_addr: nil,
            ai_next: nil
        )
        var res: UnsafeMutablePointer<addrinfo>?
        let portStr = String(max(1, min(65535, port)))
        guard getaddrinfo(host, portStr, &hints, &res) == 0, let addrList = res else {
            return nil
        }
        defer { freeaddrinfo(addrList) }

        let fd = socket(addrList.pointee.ai_family, addrList.pointee.ai_socktype, addrList.pointee.ai_protocol)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        let startedAt = Date()
        let rc = connect(fd, addrList.pointee.ai_addr, addrList.pointee.ai_addrlen)
        if rc == 0 {
            return max(1.0, Date().timeIntervalSince(startedAt) * 1000.0)
        }
        guard errno == EINPROGRESS else { return nil }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let pr = poll(&pfd, 1, timeoutMs)
        guard pr > 0 else { return nil }

        var soErr: Int32 = 0
        var soLen = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen) == 0, soErr == 0 else {
            return nil
        }
        return max(1.0, Date().timeIntervalSince(startedAt) * 1000.0)
    }

    public static func localInterfaceIPv4Addresses() -> Set<String> {
        var result: Set<String> = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return result }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            if let sa = current.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(
                    sa,
                    socklen_t(sa.pointee.sa_len),
                    &hostBuf,
                    socklen_t(hostBuf.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                ) == 0 {
                    let ip = String(cString: hostBuf)
                    if !ip.isEmpty && !ip.hasPrefix("127.") {
                        result.insert(ip)
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return result
    }

    public static func measureIcmpPingMs(host: String, timeoutSec: TimeInterval = 2.0) -> Double? {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let waitMs = max(500, Int(timeoutSec * 1000))
        let res = ProcessRunner.run(
            executable: "/sbin/ping",
            arguments: ["-c", "1", "-W", "\(waitMs)", trimmed],
            timeout: max(1.5, timeoutSec + 0.6)
        )
        guard !res.timedOut, res.status == 0 else { return nil }
        // Parse macOS ping output: "time=12.345 ms"
        if let range = res.stdout.range(of: #"time=([0-9]+(?:\.[0-9]+)?)\s*ms"#, options: .regularExpression) {
            let match = String(res.stdout[range])
            let numStr = match
                .replacingOccurrences(of: "time=", with: "")
                .replacingOccurrences(of: "ms", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let v = Double(numStr) {
                return max(0.5, v)
            }
        }
        return 1.0
    }

    /// Capability-aware multi-signal host probe:
    /// Never collapses Online/Offline to SSH alone — a device is Online if ANY of
    /// self-device, Sunshine HTTP, SSH, EasyTier Mesh peer, or ICMP ping succeeds.
    public static func probeHost(
        host: SSHHost,
        platform: DevicePlatform = .unknown,
        sunshineAddress: String? = nil,
        sunshineHttpPort: Int = 47989,
        meshOnline: Bool = false,
        meshLatencyMs: Double? = nil,
        isCurrentDevice: Bool = false,
        peerAuthToken: String = "",
        timeout: TimeInterval = 12
    ) async -> HostProbeResult {
        if isCurrentDevice {
            return HostProbeResult(
                metrics: nil,
                latencyMilliseconds: 0.1,
                errorMessage: nil,
                isReachable: true,
                sshReachable: false,
                sunshineReachable: false,
                meshReachable: meshOnline,
                pingReachable: true,
                detectedPlatform: .macos
            )
        }

        // Mobile peers (iOS / Android) are client-only: never probe SSH or Sunshine
        if platform.isMobile {
            let pingMs: Double? = meshOnline ? nil : await Task.detached(priority: .utility) {
                measureIcmpPingMs(host: host.hostName, timeoutSec: 1.5)
            }.value
            let reachable = meshOnline || (pingMs != nil)
            return HostProbeResult(
                metrics: nil,
                latencyMilliseconds: meshLatencyMs ?? pingMs,
                errorMessage: reachable ? nil : "Mobile device unreachable on LAN / Mesh",
                isReachable: reachable,
                sshReachable: false,
                sunshineReachable: false,
                meshReachable: meshOnline,
                pingReachable: pingMs != nil,
                detectedPlatform: platform
            )
        }

        let targetAddr = (sunshineAddress?.isEmpty == false ? sunshineAddress! : host.hostName)
        let targetHttpPort = sunshineHttpPort > 0 ? sunshineHttpPort : 47989

        // 1. Parallel Sunshine HTTP probe (fast TCP gate first so unreachable hosts fail in <1.5s)
        async let sunshineProbeTask: (info: SunshineServerInfo?, rttMs: Double?) = {
            guard !targetAddr.isEmpty else { return (nil, nil) }
            let tcpRtt = await Task.detached(priority: .utility) {
                measureTcpRttMs(host: targetAddr, port: targetHttpPort, timeoutMs: 1500)
            }.value
            guard let tcpRtt else { return (nil, nil) }
            do {
                let info = try await SunshineClient.shared.fetchServerInfo(address: targetAddr, httpPort: targetHttpPort)
                return (info, tcpRtt)
            } catch {
                // Port responded on TCP even if HTTPS/XML failed — still proves Sunshine host port is alive
                return (nil, tcpRtt)
            }
        }()

        // 2. Parallel SSH probe (fast TCP preflight when no ProxyJump so Windows without sshd returns in ~2ms!)
        async let sshProbeTask: HostProbeResult = {
            if host.proxyJump == nil {
                let tcpWait: Int32 = (platform == .windows) ? 1500 : 1800
                let tcpRtt = await Task.detached(priority: .utility) {
                    measureTcpRttMs(host: host.hostName, port: host.port, timeoutMs: tcpWait)
                }.value
                if tcpRtt == nil {
                    return HostProbeResult(
                        metrics: nil,
                        latencyMilliseconds: nil,
                        errorMessage: platform == .windows
                            ? "Windows SSH not enabled"
                            : "SSH port \(host.port) unreachable",
                        isReachable: false,
                        sshReachable: false
                    )
                }
            }
            if platform == .windows {
                return await collectWindows(host: host, timeout: timeout)
            }
            return await collect(host: host, timeout: timeout)
        }()

        // 2b. Parallel Zero-SSH Peer File Agent probe (TCP 48025) when signed into an account
        async let peerAgentProbeTask: Bool = {
            guard !targetAddr.isEmpty, !peerAuthToken.isEmpty else { return false }
            let ping = await PeerFileTransferClient.ping(host: targetAddr, authToken: peerAuthToken, timeoutMs: 900)
            return ping?.ok == true
        }()

        let sunHit = await sunshineProbeTask
        let sshRes = await sshProbeTask
        let fileAgentReachable = await peerAgentProbeTask

        let sunshineReachable = (sunHit.info != nil) || (sunHit.rttMs != nil)
        let sshReachable = (sshRes.metrics != nil) || sshRes.sshReachable

        // 2c. Zero-SSH PeerFS Metrics fallback (TCP 48025 GET /peer/v1/metrics) when SSH metrics
        // are unavailable (e.g. Windows without OpenSSH, or Mac/Linux without SSH key auth).
        var resolvedMetrics: HostMetrics? = sshRes.metrics
        if resolvedMetrics == nil && fileAgentReachable && !targetAddr.isEmpty && !peerAuthToken.isEmpty {
            if let peerMetrics = await PeerFileTransferClient.getHostMetrics(
                host: targetAddr,
                authToken: peerAuthToken,
                timeoutMs: 2200
            ) {
                resolvedMetrics = peerMetrics.toHostMetrics(fallbackHostname: host.alias)
            }
        }

        // 3. ICMP ping fallback if neither Sunshine nor SSH nor Mesh peer nor File Agent confirmed reachability
        var pingMs: Double? = nil
        if !sunshineReachable && !sshReachable && !meshOnline && !fileAgentReachable && host.proxyJump == nil {
            pingMs = await Task.detached(priority: .utility) {
                measureIcmpPingMs(host: host.hostName, timeoutSec: 1.8)
            }.value
        }

        let isReachable = sshReachable || sunshineReachable || meshOnline || fileAgentReachable || (pingMs != nil)
        let bestLatency = sshRes.metrics != nil
            ? sshRes.latencyMilliseconds
            : (sunHit.rttMs ?? meshLatencyMs ?? pingMs ?? sshRes.latencyMilliseconds)

        let detectedPlatform: DevicePlatform? = {
            if let m = resolvedMetrics {
                let inferred = DevicePlatform(rawPlatform: nil, osName: m.osName)
                if inferred != .unknown { return inferred }
            }
            return platform != .unknown ? platform : nil
        }()

        return HostProbeResult(
            metrics: resolvedMetrics,
            latencyMilliseconds: bestLatency,
            errorMessage: isReachable ? sshRes.errorMessage : (sshRes.errorMessage ?? "Host unreachable on LAN / Mesh"),
            isReachable: isReachable,
            sshReachable: sshReachable,
            sunshineReachable: sunshineReachable,
            sunshineBusy: (sunHit.info?.currentGame ?? 0) != 0,
            meshReachable: meshOnline,
            pingReachable: pingMs != nil,
            fileAgentReachable: fileAgentReachable,
            detectedPlatform: detectedPlatform,
            sunshineServerName: sunHit.info?.hostname,
            sunshinePaired: sunHit.info?.pairStatus,
            sunshineHttpPort: sunHit.info != nil ? targetHttpPort : nil,
            sunshineHttpsPort: sunHit.info?.httpsPort
        )
    }

    public static func collect(
        host: SSHHost,
        timeout: TimeInterval = 16
    ) async -> HostProbeResult {
        await Task.detached(priority: .utility) {
            ensureControlDirectory()
            let startedAt = Date()
            let (connOpts, dest) = host.sshConnectionArguments(forSCP: false)
            var args = [
                "-T",
                "-o", "BatchMode=yes",
                "-o", "StrictHostKeyChecking=accept-new",
                "-o", "ControlMaster=auto",
                "-o", "ControlPath=\(controlPathTemplate)",
                "-o", "ControlPersist=60",
                "-o", "ConnectTimeout=5",
                "-o", "ConnectionAttempts=1",
                "-o", "ServerAliveInterval=4",
                "-o", "ServerAliveCountMax=1",
                "-o", "ClearAllForwardings=yes",
                "-o", "LogLevel=ERROR"
            ]
            args.append(contentsOf: connOpts)
            args.append(contentsOf: [dest, "/bin/sh", "-s"])
            let result = ProcessRunner.run(
                executable: "/usr/bin/ssh",
                arguments: args,
                input: metricsScript,
                timeout: timeout
            )
            let totalElapsedMs = Date().timeIntervalSince(startedAt) * 1_000

            if result.timedOut {
                evictMuxSocket(for: host)
                return HostProbeResult(
                    metrics: nil,
                    latencyMilliseconds: totalElapsedMs,
                    errorMessage: "Connection timed out"
                )
            }

            if let metrics = RemoteMetricsParser.parse(result.stdout) {
                let warmTcpRtt: Double? = (host.proxyJump == nil)
                    ? measureTcpRttMs(host: host.hostName, port: host.port)
                    : nil
                let scriptMs = metrics.scriptDurationMilliseconds ?? 0
                let effectiveRTT = warmTcpRtt ?? max(1, totalElapsedMs - scriptMs)
                return HostProbeResult(
                    metrics: metrics,
                    latencyMilliseconds: effectiveRTT,
                    errorMessage: nil,
                    isReachable: true,
                    sshReachable: true
                )
            }

            evictMuxSocket(for: host)
            let errCombined = result.stderr + "\n" + result.stdout
            if errCombined.localizedCaseInsensitiveContains("is not recognized") ||
                errCombined.contains("不是内部或外部命令") ||
                errCombined.contains("找不到指定的路径") ||
                errCombined.localizedCaseInsensitiveContains("cannot find the path") ||
                (errCombined.localizedCaseInsensitiveContains("not found") && errCombined.localizedCaseInsensitiveContains("/bin/sh")) ||
                ((result.status == 1 || result.status == 3) && result.stdout.isEmpty && result.stderr.contains("\u{FFFD}")) {
                return await collectWindows(host: host, timeout: timeout)
            }
            let error = meaningfulError(from: result.stderr)
            return HostProbeResult(
                metrics: nil,
                latencyMilliseconds: totalElapsedMs,
                errorMessage: error ?? "Remote metrics collection failed"
            )
        }.value
    }

    public static func collectWindows(
        host: SSHHost,
        timeout: TimeInterval = 16
    ) async -> HostProbeResult {
        await Task.detached(priority: .utility) {
            ensureControlDirectory()
            let startedAt = Date()
            let (connOpts, dest) = host.sshConnectionArguments(forSCP: false)
            var args = [
                "-T",
                "-n",
                "-o", "BatchMode=yes",
                "-o", "StrictHostKeyChecking=accept-new",
                "-o", "ControlMaster=auto",
                "-o", "ControlPath=\(controlPathTemplate)",
                "-o", "ControlPersist=60",
                "-o", "ConnectTimeout=5",
                "-o", "ConnectionAttempts=1",
                "-o", "ServerAliveInterval=4",
                "-o", "ServerAliveCountMax=1",
                "-o", "ClearAllForwardings=yes",
                "-o", "LogLevel=ERROR"
            ]
            args.append(contentsOf: connOpts)
            args.append(contentsOf: [
                dest,
                windowsMetricsRemoteCommand
            ])
            let result = ProcessRunner.run(
                executable: "/usr/bin/ssh",
                arguments: args,
                input: nil,
                timeout: timeout
            )
            let totalElapsedMs = Date().timeIntervalSince(startedAt) * 1_000
            if result.timedOut {
                evictMuxSocket(for: host)
                return HostProbeResult(metrics: nil, latencyMilliseconds: totalElapsedMs, errorMessage: "Connection timed out")
            }
            if let metrics = RemoteMetricsParser.parse(result.stdout) {
                let warmTcpRtt: Double? = (host.proxyJump == nil)
                    ? measureTcpRttMs(host: host.hostName, port: host.port)
                    : nil
                let effectiveRTT = warmTcpRtt ?? max(1, totalElapsedMs)
                return HostProbeResult(
                    metrics: metrics,
                    latencyMilliseconds: effectiveRTT,
                    errorMessage: nil,
                    isReachable: true,
                    sshReachable: true,
                    detectedPlatform: .windows
                )
            }
            evictMuxSocket(for: host)
            let error = meaningfulError(from: result.stderr)
            return HostProbeResult(
                metrics: nil,
                latencyMilliseconds: totalElapsedMs,
                errorMessage: error ?? "Windows SSH metrics collection failed"
            )
        }.value
    }

    /// Self-contained UTF-8 Base64 Windows metrics command (~4.2 KB, well under cmd.exe's 8,191-char limit).
    /// Supports NVIDIA (`nvidia-smi`) AND AMD/Intel via 64-bit Registry `qwMemorySize` + live WDDM GPU Performance Counters.
    /// NEVER uses `[Console]::In.ReadToEnd()` over Windows OpenSSH (prevents zombie powershell.exe/conhost.exe leaks).
    static let windowsMetricsRemoteCommand: String = {
        let b64 = Data(windowsMetricsScript.utf8).base64EncodedString()
        return "powershell -NoProfile -NonInteractive -InputFormat None -Command \"iex([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('\(b64)')))\""
    }()

    static let windowsMetricsScript = #"$ErrorActionPreference='SilentlyContinue';$ProgressPreference='SilentlyContinue';[Console]::OutputEncoding=[Text.Encoding]::UTF8;$os=gcim Win32_OperatingSystem;$cpu=gcim Win32_Processor|select -First 1;$d=gcim Win32_LogicalDisk -Filter "DeviceID='C:'";'NODEDECK_BEGIN';"HOSTNAME=$env:COMPUTERNAME";"OS=$(($os.Caption-replace'Microsoft ','').Trim())";"KERNEL=Windows $($os.Version)";"ARCH=$env:PROCESSOR_ARCHITECTURE";"USER=$env:USERNAME";"HOME_DIR=$env:USERPROFILE";'Documents','Desktop','Downloads','Projects','code'|%{$p=Join-Path $env:USERPROFILE $_;if(Test-Path $p){"CANDIDATE_DIR=$p"}};"CPU_MODEL=$($cpu.Name.Trim())";"CPU_CORES=$([Environment]::ProcessorCount)";$lp=[double]$cpu.LoadPercentage;"CPU_USAGE=$([math]::Round($lp,1))";"LOAD1=$([math]::Round($lp/100*[Environment]::ProcessorCount,2))";'LOAD5=0';'LOAD15=0';"UPTIME_SECONDS=$(if($os.LastBootUpTime){[int]((Get-Date)-$os.LastBootUpTime).TotalSeconds}else{0})";$mt=[uint64]$os.TotalVisibleMemorySize*1024;$mf=[uint64]$os.FreePhysicalMemory*1024;"MEM_TOTAL=$mt";"MEM_AVAILABLE=$mf";'SWAP_TOTAL=0';'SWAP_FREE=0';if($d){$dt=[uint64]$d.Size;$df=[uint64]$d.FreeSpace;"DISK_TOTAL=$dt";"DISK_USED=$(if($dt -ge $df){$dt-$df}else{0})";"DISK_AVAILABLE=$df"};if(gcm nvidia-smi){& nvidia-smi --query-gpu=name,utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw --format=csv,noheader,nounits 2>$null|%{if($_.Trim()){"GPU=$($_.Trim()), active"}}}else{$rg=@{};gp 'HKLM:\SYSTEM\ControlSet001\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}\0*'|?{$_.DriverDesc}|%{$q=$_.'HardwareInformation.qwMemorySize';if($q -gt 0){$rg[$_.DriverDesc.Trim()]=[math]::Round([double]$q/1MB)}};$cs=(Get-Counter '\GPU Adapter Memory(*)\Dedicated Usage','\GPU Adapter Memory(*)\Shared Usage','\GPU Engine(*)\Utilization Percentage').CounterSamples|?{$_.CookedValue -gt 0};$dm=@($cs|?{$_.Path-like'*\dedicated usage'}|Sort CookedValue -Desc);$sm=@($cs|?{$_.Path-like'*\shared usage'}|Sort CookedValue -Desc);$um=@{};$cs|?{$_.Path-like'*\utilization percentage'}|%{if($_.InstanceName-match'luid_[^_]+_[^_]+'){$um[$matches[0]]+=$_.CookedValue}};$vs=@(gcim Win32_VideoController|?{$_.PNPDeviceID-like'PCI\*'});if(!$vs.Count){$vs=@(gcim Win32_VideoController|?{$_.Name})};$i=0;foreach($v in $vs){$n=$v.Name.Trim();$t=if($rg[$n]){$rg[$n]}elseif($v.AdapterRAM -gt 0){[math]::Round([double]$v.AdapterRAM/1MB)}else{0};$u=0;$l='';if($i -lt $dm.Count){$u=[math]::Round($dm[$i].CookedValue/1MB);if($dm[$i].InstanceName-match'luid_[^_]+_[^_]+'){$l=$matches[0]}}elseif($i -lt $sm.Count){$u=[math]::Round($sm[$i].CookedValue/1MB);if($sm[$i].InstanceName-match'luid_[^_]+_[^_]+'){$l=$matches[0]}};if(!$l -and $um.Count){$l=($um.GetEnumerator()|Sort Value -Desc|select -First 1).Key};$ut=if($l -and $um[$l]){[math]::Min(100,[math]::Round($um[$l],1))}else{0.0};"GPU=$n, $ut, $u, $(if($t -gt 0){$t}else{'N/A'}), N/A, N/A, active";$i++}};$mb=[math]::Max(1.0,[double]$mt);gps|Sort WorkingSet64 -Desc|select -First 5|%{"PROC=$($_.ProcessName-replace'\|',' ')|0.0|$([math]::Round([double]$_.WorkingSet64*100/$mb,1))"};'NODEDECK_END'"#

    private static func meaningfulError(from stderr: String) -> String? {
        let lines = stderr
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        if let last = lines.last {
            let localized: String
            switch true {
            case last.localizedCaseInsensitiveContains("operation timed out"),
                 last.localizedCaseInsensitiveContains("connection timed out"):
                localized = "Connection timed out"
            case last.localizedCaseInsensitiveContains("connection refused"):
                localized = "Connection refused (check tunnel or sshd)"
            case last.localizedCaseInsensitiveContains("permission denied"):
                localized = "Authentication failed or permission denied"
            case last.localizedCaseInsensitiveContains("no route to host"),
                 last.localizedCaseInsensitiveContains("network is unreachable"):
                localized = "Network unreachable"
            case last.localizedCaseInsensitiveContains("could not resolve hostname"):
                localized = "Could not resolve hostname"
            case last.localizedCaseInsensitiveContains("host key verification failed"):
                localized = "Host key verification failed"
            case last.localizedCaseInsensitiveContains("connection closed"):
                localized = "Connection closed by remote"
            default:
                localized = last
            }

            if localized.count > 180 {
                return String(localized.prefix(177)) + "..."
            }
            return localized
        }
        return nil
    }

    static let metricsScript = #"""
printf 'NODEDECK_BEGIN\n'
t_start=$(awk '{print $1}' /proc/uptime 2>/dev/null)
printf 'HOSTNAME=%s\n' "$(hostname 2>/dev/null)"
if [ "$(uname -s 2>/dev/null)" = "Darwin" ]; then
  printf 'OS=macOS %s\n' "$(sw_vers -productVersion 2>/dev/null || printf Darwin)"
  printf 'KERNEL=%s\n' "$(uname -sr 2>/dev/null)"
  printf 'ARCH=%s\n' "$(uname -m 2>/dev/null)"
  printf 'USER=%s\n' "$(id -un 2>/dev/null)"
  printf 'HOME_DIR=%s\n' "${HOME:-}"
  printf 'CPU_MODEL=%s\n' "$(sysctl -n machdep.cpu.brand_string 2>/dev/null || printf 'Apple Silicon')"
  printf 'CPU_CORES=%s\n' "$(sysctl -n hw.ncpu 2>/dev/null || printf 0)"
  cpu_u=$(top -l 1 -n 0 2>/dev/null | awk -F'[:%, ]+' '/CPU usage/ {printf "%.1f", $3 + $5; exit}')
  if [ -z "$cpu_u" ]; then
    ncpu=$(sysctl -n hw.ncpu 2>/dev/null || printf 1)
    cpu_u=$(ps -A -o %cpu 2>/dev/null | awk -v n="${ncpu:-1}" '{s+=$1} END {v=(n>0?s/n:s); if(v>100) v=100; printf "%.1f", v}')
  fi
  printf 'CPU_USAGE=%s\n' "${cpu_u:-0.0}"
  set -- $(sysctl -n vm.loadavg 2>/dev/null | tr -d '{}')
  printf 'LOAD1=%s\nLOAD5=%s\nLOAD15=%s\n' "${1:-0}" "${2:-0}" "${3:-0}"
  bt=$(sysctl -n kern.boottime 2>/dev/null | awk -F'[=, ]+' '{for(i=1;i<=NF;i++) if($i=="sec") {print $(i+1); exit}}')
  now_s=$(date +%s 2>/dev/null)
  if [ "${bt:-0}" -gt 1000000000 ] && [ "${now_s:-0}" -gt "$bt" ]; then printf 'UPTIME_SECONDS=%s\n' "$(( now_s - bt ))"; fi
  mem_total_b=$(sysctl -n hw.memsize 2>/dev/null || printf 0)
  pg_sz=$(pagesize 2>/dev/null || printf 16384)
  mem_avail_b=$(vm_stat 2>/dev/null | awk -v ps="$pg_sz" '/Pages free:|Pages inactive:|Pages speculative:/ {gsub(/\./,"",$NF); sum+=$NF} END {printf "%.0f", sum*ps}')
  printf 'MEM_TOTAL=%s\n' "${mem_total_b:-0}"
  printf 'MEM_AVAILABLE=%s\n' "${mem_avail_b:-0}"
  printf 'SWAP_TOTAL=0\nSWAP_FREE=0\n'
  df -Pk / 2>/dev/null | awk 'NR==2 {t=$2*1024; a=$4*1024; u=(t>=a ? t-a : $3*1024); printf "DISK_TOTAL=%d\nDISK_USED=%d\nDISK_AVAILABLE=%d\n", t, u, a}'
  ps -eo pcpu=,pmem=,comm= -r 2>/dev/null | head -n 5 | awk 'NF >= 3 { cpu=$1; mem=$2; $1=""; $2=""; sub(/^[[:space:]]+/, ""); printf "PROC=%s|%s|%s\n", $0, cpu, mem }'
  printf 'NODEDECK_END\n'
  exit 0
fi
printf 'OS=%s\n' "$(. /etc/os-release 2>/dev/null; printf '%s' "${PRETTY_NAME:-${NAME:-$(uname -s 2>/dev/null || printf Linux)}}")"
printf 'KERNEL=%s\n' "$(uname -sr 2>/dev/null)"
printf 'ARCH=%s\n' "$(uname -m 2>/dev/null)"
printf 'USER=%s\n' "$(id -un 2>/dev/null)"
printf 'HOME_DIR=%s\n' "${HOME:-}"
if [ -n "${HOME:-}" ]; then
  for cand in project projects PycharmProjects workspace code server Documents Downloads; do
    if [ -d "$HOME/$cand" ]; then
      printf 'CANDIDATE_DIR=%s/%s\n' "$HOME" "$cand"
    fi
  done
fi
printf 'CPU_MODEL=%s\n' "$(awk -F: '/model name|Model/ {gsub(/^ +/, "", $2); print $2; exit}' /proc/cpuinfo 2>/dev/null)"
printf 'CPU_CORES=%s\n' "$(getconf _NPROCESSORS_ONLN 2>/dev/null || nproc 2>/dev/null || printf 0)"
set -- $(awk '/^cpu / {print $2,$3,$4,$5,$6,$7,$8,$9; exit}' /proc/stat 2>/dev/null)
cpu_total_1=$(( ${1:-0} + ${2:-0} + ${3:-0} + ${4:-0} + ${5:-0} + ${6:-0} + ${7:-0} + ${8:-0} ))
cpu_idle_1=$(( ${4:-0} + ${5:-0} ))
sleep 0.25 2>/dev/null || sleep 1
set -- $(awk '/^cpu / {print $2,$3,$4,$5,$6,$7,$8,$9; exit}' /proc/stat 2>/dev/null)
cpu_total_2=$(( ${1:-0} + ${2:-0} + ${3:-0} + ${4:-0} + ${5:-0} + ${6:-0} + ${7:-0} + ${8:-0} ))
cpu_idle_2=$(( ${4:-0} + ${5:-0} ))
printf 'CPU_USAGE=%s\n' "$(awk -v t1="$cpu_total_1" -v i1="$cpu_idle_1" -v t2="$cpu_total_2" -v i2="$cpu_idle_2" 'BEGIN { dt=t2-t1; di=i2-i1; if (dt > 0) printf "%.1f", 100*(dt-di)/dt; else printf "0.0" }')"
set -- $(cat /proc/loadavg 2>/dev/null)
printf 'LOAD1=%s\n' "${1:-0}"
printf 'LOAD5=%s\n' "${2:-0}"
printf 'LOAD15=%s\n' "${3:-0}"
printf 'UPTIME_SECONDS=%s\n' "$(awk '{printf "%d", $1}' /proc/uptime 2>/dev/null)"
mem_total_kb=$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null)
mem_available_kb=$(awk '/^MemAvailable:/ {print $2; exit}' /proc/meminfo 2>/dev/null)
if [ -z "$mem_available_kb" ]; then
  mem_available_kb=$(awk '/^MemFree:/ {print $2; exit}' /proc/meminfo 2>/dev/null)
fi
swap_total_kb=$(awk '/^SwapTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null)
swap_free_kb=$(awk '/^SwapFree:/ {print $2; exit}' /proc/meminfo 2>/dev/null)
printf 'MEM_TOTAL=%s\n' "$(( ${mem_total_kb:-0} * 1024 ))"
printf 'MEM_AVAILABLE=%s\n' "$(( ${mem_available_kb:-0} * 1024 ))"
printf 'SWAP_TOTAL=%s\n' "$(( ${swap_total_kb:-0} * 1024 ))"
printf 'SWAP_FREE=%s\n' "$(( ${swap_free_kb:-0} * 1024 ))"
df -Pk / 2>/dev/null | awk 'NR==2 {printf "DISK_TOTAL=%d\nDISK_USED=%d\nDISK_AVAILABLE=%d\n", $2*1024, $3*1024, $4*1024}'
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
  if [ -z "$gpu_name" ]; then
    case "$dev_id" in
      0x7590) gpu_name="AMD Radeon RX 9060 XT" ;;
      0x7550) gpu_name="AMD Radeon RX 9070 XT" ;;
      0x7551) gpu_name="AMD Radeon RX 9070" ;;
      0x744c) gpu_name="AMD Radeon RX 7900 XTX" ;;
      0x7448) gpu_name="AMD Radeon PRO W7900" ;;
      0x747e) gpu_name="AMD Radeon RX 7800 XT" ;;
      0x7480) gpu_name="AMD Radeon RX 7700 XT" ;;
      *) gpu_name="AMD Radeon GPU ($dev_id)" ;;
    esac
  fi
  pstate=$(cat "$card_dev/power/runtime_status" 2>/dev/null)
  util=$(cat "$card_dev/gpu_busy_percent" 2>/dev/null)
  if [ -z "$util" ] && [ "$pstate" = "suspended" ]; then
    util="0"
  fi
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
ps -ww -eo pcpu=,pmem=,args= --sort=-pcpu 2>/dev/null | head -n 5 | awk 'NF >= 3 { cpu=$1; mem=$2; $1=""; $2=""; sub(/^[[:space:]]+/, ""); gsub(/\|/, " "); if (length($0) > 220) $0 = substr($0, 1, 217) "..."; printf "PROC=%s|%s|%s\n", $0, cpu, mem }'
t_end=$(awk '{print $1}' /proc/uptime 2>/dev/null)
if [ -n "$t_start" ] && [ -n "$t_end" ]; then
  awk -v s="$t_start" -v e="$t_end" 'BEGIN { d=(e-s)*1000; if (d >= 0) printf "SCRIPT_MS=%.1f\n", d }'
fi
printf 'NODEDECK_END\n'
"""#
}

public enum RemoteMetricsParser {
    public static func parse(_ output: String, capturedAt: Date = Date()) -> HostMetrics? {
        let hasNodeDeckMarkers = output.contains("NODEDECK_BEGIN") && output.contains("NODEDECK_END")
        let hasLegacyMarkers = output.contains("SSHDECK_BEGIN") && output.contains("SSHDECK_END")
        guard hasNodeDeckMarkers || hasLegacyMarkers else {
            return nil
        }

        var values: [String: String] = [:]
        var gpuLines: [String] = []
        var processLines: [String] = []
        var slurmNodeLines: [String] = []
        var candidateDirs: [String] = []

        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            guard let separator = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<separator])
            let value = String(line[line.index(after: separator)...])

            switch key {
            case "GPU":
                gpuLines.append(value)
            case "PROC":
                processLines.append(value)
            case "SLURM_NODE":
                slurmNodeLines.append(value)
            case "CANDIDATE_DIR":
                if !value.isEmpty {
                    candidateDirs.append(value)
                }
            default:
                values[key] = value
            }
        }

        guard let hostname = values["HOSTNAME"], !hostname.isEmpty else {
            return nil
        }

        let slurmNodes = slurmNodeLines.compactMap(parseSlurmNode)
        let slurm = values["SLURM"] == "1" && !slurmNodes.isEmpty
            ? SlurmInfo(nodes: slurmNodes)
            : nil

        return HostMetrics(
            hostname: hostname,
            osName: values["OS"] ?? "Linux",
            kernel: values["KERNEL"] ?? "",
            architecture: values["ARCH"] ?? "",
            user: values["USER"] ?? "",
            homeDirectory: values["HOME_DIR"] ?? "",
            candidateDirectories: candidateDirs,
            cpuModel: values["CPU_MODEL"] ?? "",
            cpuCores: Int(values["CPU_CORES"] ?? "") ?? 0,
            cpuUsage: Double(values["CPU_USAGE"] ?? "") ?? 0,
            load1: Double(values["LOAD1"] ?? "") ?? 0,
            load5: Double(values["LOAD5"] ?? "") ?? 0,
            load15: Double(values["LOAD15"] ?? "") ?? 0,
            memoryTotal: UInt64(values["MEM_TOTAL"] ?? "") ?? 0,
            memoryAvailable: UInt64(values["MEM_AVAILABLE"] ?? "") ?? 0,
            swapTotal: UInt64(values["SWAP_TOTAL"] ?? "") ?? 0,
            swapFree: UInt64(values["SWAP_FREE"] ?? "") ?? 0,
            diskTotal: UInt64(values["DISK_TOTAL"] ?? "") ?? 0,
            diskUsed: UInt64(values["DISK_USED"] ?? "") ?? 0,
            diskAvailable: UInt64(values["DISK_AVAILABLE"] ?? "") ?? 0,
            uptimeSeconds: TimeInterval(values["UPTIME_SECONDS"] ?? "") ?? 0,
            gpus: gpuLines.compactMap(parseGPU),
            processes: processLines.compactMap(parseProcess),
            slurm: slurm,
            scriptDurationMilliseconds: Double(values["SCRIPT_MS"] ?? ""),
            capturedAt: capturedAt
        )
    }

    private static func parseGPU(_ rawLine: String) -> GPUInfo? {
        let fields = rawLine.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let name = fields.first, !name.isEmpty else { return nil }

        func number(at index: Int) -> Double? {
            guard fields.indices.contains(index) else { return nil }
            let value = fields[index]
            guard value != "[N/A]", value != "N/A", !value.isEmpty else { return nil }
            return Double(value)
        }

        let stateField = fields.indices.contains(6) ? fields[6].lowercased() : ""
        let isSleeping = stateField == "suspended"

        return GPUInfo(
            name: name,
            utilization: number(at: 1),
            memoryUsedMB: number(at: 2),
            memoryTotalMB: number(at: 3),
            temperatureC: number(at: 4),
            powerW: number(at: 5),
            isSleeping: isSleeping
        )
    }

    private static func parseProcess(_ rawLine: String) -> RemoteProcess? {
        let fields = rawLine.split(separator: "|", omittingEmptySubsequences: false)
            .map(String.init)
        guard fields.count >= 3, !fields[0].isEmpty else { return nil }
        return RemoteProcess(
            name: fields[0],
            cpuPercent: Double(fields[1]) ?? 0,
            memoryPercent: Double(fields[2]) ?? 0
        )
    }

    private static func parseSlurmNode(_ rawLine: String) -> SlurmNode? {
        let fields = rawLine.split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard fields.count >= 7, !fields[0].isEmpty else { return nil }

        let cpuParts = fields[3].split(separator: "/").compactMap { Int($0) }
        guard cpuParts.count >= 4 else { return nil }

        let partition = fields[1].hasSuffix("*")
            ? String(fields[1].dropLast())
            : fields[1]

        return SlurmNode(
            name: fields[0],
            partition: partition,
            state: fields[2],
            allocatedCPUs: cpuParts[0],
            idleCPUs: cpuParts[1],
            otherCPUs: cpuParts[2],
            totalCPUs: cpuParts[3],
            memoryMB: UInt64(fields[4]) ?? 0,
            gres: fields[5],
            features: fields[6]
        )
    }
}
