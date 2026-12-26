import AppKit
import Combine
import SwiftUI

// MARK: - Live Engine Models (lightweight snapshot from nodedeck-engine loopback API)

struct NdMenuHostItem: Identifiable, Equatable {
  let id: String
  let alias: String
  let platform: String
  let activeAddress: String
  let virtualIp: String
  let httpPort: Int
  let pinned: Bool
  let online: Bool
  let latencyMs: Double?
  let routeBadge: String
  let sunshineReachable: Bool
  let sshReachable: Bool
  let recentVsCodePaths: [String]
}

struct NdMenuMountItem: Identifiable, Equatable {
  let id: String
  let hostId: String
  let hostAlias: String
  let label: String
  let localPath: String
  let mounted: Bool
}

@MainActor
final class MenuBarEngineClient: ObservableObject {
  @Published var hosts: [NdMenuHostItem] = []
  @Published var mounts: [NdMenuMountItem] = []
  @Published var isChinese: Bool = Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") == true
  @Published var launchAtLogin: Bool = false
  @Published var silentStart: Bool = false
  @Published var localVirtualIp: String = ""
  @Published var localHostRunning: Bool = false
  @Published var isRefreshing: Bool = false
  @Published var busyHostId: String? = nil
  @Published var statusBanner: String? = nil

  private var pollTimer: Timer?
  private var bannerTimer: Timer?
  private let isVsCodeInstalled: Bool = FileManager.default.fileExists(
    atPath: "/Applications/Visual Studio Code.app"
  ) || FileManager.default.fileExists(
    atPath: NSHomeDirectory() + "/Applications/Visual Studio Code.app"
  )

  var onlineCount: Int {
    hosts.filter(\.online).count
  }

  var mountedCount: Int {
    mounts.filter(\.mounted).count
  }

  var remoteDesktopHosts: [NdMenuHostItem] {
    hosts
      .filter { $0.online && $0.sunshineReachable }
      .sorted { lhs, rhs in
        if lhs.pinned != rhs.pinned { return lhs.pinned }
        let l = lhs.latencyMs ?? 99999
        let r = rhs.latencyMs ?? 99999
        if abs(l - r) > 1.0 { return l < r }
        return lhs.alias.localizedCaseInsensitiveCompare(rhs.alias) == .orderedAscending
      }
  }

  var quickHosts: [NdMenuHostItem] {
    Array(
      hosts.sorted { lhs, rhs in
        if lhs.online != rhs.online { return lhs.online }
        if lhs.pinned != rhs.pinned { return lhs.pinned }
        return lhs.alias.localizedCaseInsensitiveCompare(rhs.alias) == .orderedAscending
      }.prefix(6)
    )
  }

  var hasVsCode: Bool { isVsCodeInstalled }

  func startPolling() {
    guard pollTimer == nil else { return }
    refresh(probeAll: false)
    pollTimer = Timer.scheduledTimer(withTimeInterval: 12.0, repeats: true) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.refresh(probeAll: false)
      }
    }
  }

  func stopPolling() {
    pollTimer?.invalidate()
    pollTimer = nil
    bannerTimer?.invalidate()
    bannerTimer = nil
  }

  func t(_ zh: String, _ en: String) -> String {
    isChinese ? zh : en
  }

  func mountedItems(for host: NdMenuHostItem) -> [NdMenuMountItem] {
    mounts.filter { m in
      guard m.mounted else { return false }
      if !m.hostId.isEmpty && m.hostId == host.id { return true }
      return !m.hostAlias.isEmpty && m.hostAlias.caseInsensitiveCompare(host.alias) == .orderedSame
    }
  }

  private func resolveStateDir() -> URL {
    if let envDir = ProcessInfo.processInfo.environment["NODEDECK_STATE_DIR"]?
      .trimmingCharacters(in: .whitespacesAndNewlines),
      !envDir.isEmpty
    {
      return URL(fileURLWithPath: envDir, isDirectory: true)
    }
    return FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Application Support/NodeDeck", isDirectory: true)
  }

  private func readEngineEndpoint() -> (port: Int, token: String)? {
    let dir = resolveStateDir()
    guard
      let portRaw = try? String(contentsOf: dir.appendingPathComponent("ui-port.txt"), encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines),
      let port = Int(portRaw), (1...65535).contains(port),
      let token = try? String(contentsOf: dir.appendingPathComponent("ui-token.txt"), encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines),
      !token.isEmpty
    else {
      return nil
    }
    return (port, token)
  }

  private func callApi(
    method: String,
    path: String,
    body: [String: Any]? = nil,
    timeout: TimeInterval = 15.0
  ) async -> [String: Any]? {
    guard let ep = readEngineEndpoint(),
      let url = URL(string: "http://127.0.0.1:\(ep.port)\(path)")
    else {
      return nil
    }
    var req = URLRequest(url: url)
    req.httpMethod = method
    req.timeoutInterval = timeout
    req.setValue(ep.token, forHTTPHeaderField: "X-NodeDeck-UI-Token")
    req.setValue("application/json", forHTTPHeaderField: "Accept")
    if let body = body {
      req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
      req.httpBody = try? JSONSerialization.data(withJSONObject: body)
    } else if method == "POST" {
      req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
      req.httpBody = Data("{}".utf8)
    }
    do {
      let (data, response) = try await URLSession.shared.data(for: req)
      guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
      }
      return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    } catch {
      return nil
    }
  }

  private func isApiSuccess(_ res: [String: Any]?) -> Bool {
    guard let res else { return false }
    if let ok = res["ok"] as? Bool {
      return ok
    }
    return res["hosts"] != nil || res["mounts"] != nil || res["state"] != nil
  }

  func refresh(probeAll: Bool) {
    if isRefreshing { return }
    isRefreshing = true
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer { self.isRefreshing = false }

      if probeAll {
        _ = await self.callApi(method: "POST", path: "/api/probe_all", timeout: 25.0)
      }

      async let stateRes = self.callApi(method: "GET", path: "/api/state", timeout: 8.0)
      async let mountsRes = self.callApi(method: "GET", path: "/api/mounts", timeout: 8.0)

      if let state = await stateRes, self.isApiSuccess(state) {
        self.applyState(state)
      }
      if let mRes = await mountsRes, self.isApiSuccess(mRes) {
        self.applyMounts(mRes)
      }
    }
  }

  private func applyState(_ root: [String: Any]) {
    let state = (root["state"] as? [String: Any]) ?? root

    if let settings = state["settings"] as? [String: Any] {
      if let lang = settings["language"] as? String {
        isChinese = lang.lowercased().hasPrefix("zh")
      }
      if let v = settings["launch_at_login"] as? Bool {
        launchAtLogin = v
      }
      if let v = settings["silent_start"] as? Bool {
        silentStart = v
      }
    }

    if let mesh = state["mesh"] as? [String: Any] {
      localVirtualIp = (mesh["virtual_ip"] as? String) ?? ""
    }
    if let lh = state["local_host"] as? [String: Any] {
      localHostRunning = (lh["running"] as? Bool) ?? false
    }

    let probes = (state["probes"] as? [String: Any]) ?? [:]
    let rawHosts = (state["hosts"] as? [[String: Any]]) ?? []

    var parsed: [NdMenuHostItem] = []
    parsed.reserveCapacity(rawHosts.count)
    for h in rawHosts {
      guard let id = h["id"] as? String, !id.isEmpty else { continue }
      let p = (probes[id] as? [String: Any]) ?? [:]
      let isCurrent = (p["is_current_device"] as? Bool) ?? false
      if isCurrent { continue }

      let alias = (h["alias"] as? String) ?? id
      let platform = (h["platform"] as? String) ?? ""
      let virtualIp = (h["virtual_ip"] as? String) ?? ""
      let activeAddr = (p["active_address"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        ?? (virtualIp.isEmpty ? ((h["hostname"] as? String) ?? "") : virtualIp)
      let httpPort = (h["http_port"] as? Int) ?? 47989
      let pinned = (h["pinned"] as? Bool) ?? false
      let online = (p["online"] as? Bool) ?? false
      let latencyMs = (p["latency_ms"] as? NSNumber)?.doubleValue
      let routeBadge = (p["route_badge"] as? String) ?? ""
      let sun = (p["sunshine_reachable"] as? Bool) ?? false
      let ssh = (p["ssh_reachable"] as? Bool) ?? false
      let recentVs = (h["recent_vscode_paths"] as? [String]) ?? []

      parsed.append(
        NdMenuHostItem(
          id: id,
          alias: alias,
          platform: platform,
          activeAddress: activeAddr,
          virtualIp: virtualIp,
          httpPort: httpPort,
          pinned: pinned,
          online: online,
          latencyMs: latencyMs,
          routeBadge: routeBadge,
          sunshineReachable: sun,
          sshReachable: ssh,
          recentVsCodePaths: recentVs
        )
      )
    }
    hosts = parsed
  }

  private func applyMounts(_ res: [String: Any]) {
    let arr = (res["mounts"] as? [[String: Any]]) ?? []
    mounts = arr.compactMap { m in
      guard let id = m["id"] as? String else { return nil }
      let localPath = (m["localPath"] as? String) ?? (m["local_path"] as? String) ?? ""
      guard !localPath.isEmpty else { return nil }
      return NdMenuMountItem(
        id: id,
        hostId: (m["hostId"] as? String) ?? (m["host_id"] as? String) ?? "",
        hostAlias: (m["hostAlias"] as? String) ?? (m["host_alias"] as? String) ?? "",
        label: (m["label"] as? String) ?? "",
        localPath: localPath,
        mounted: (m["mounted"] as? Bool) ?? false
      )
    }
  }

  private func showBanner(_ text: String) {
    statusBanner = text
    bannerTimer?.invalidate()
    bannerTimer = Timer.scheduledTimer(withTimeInterval: 3.5, repeats: false) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.statusBanner = nil
      }
    }
  }

  func startRemoteDesktop(
    for host: NdMenuHostItem,
    secondaryDisplay: Bool = false,
    onShowDashboard: @escaping () -> Void,
    onClose: @escaping () -> Void
  ) {
    busyHostId = host.id
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer { self.busyHostId = nil }
      let res = await self.callApi(
        method: "POST",
        path: "/api/stream/start",
        body: [
          "host_id": host.id,
          "secondary_display": secondaryDisplay,
          "force_takeover": false,
        ],
        timeout: 45.0
      )
      if let res = res, res["ok"] as? Bool == true {
        onClose()
      } else {
        let code = (res?["code"] as? String) ?? ""
        if code == "HOST_AUTH_REQUIRED" || code == "HOST_STREAM_BUSY" {
          onClose()
          onShowDashboard()
          return
        }
        let err = (res?["error"] as? String) ?? self.t("连接失败，请在主面板查看详情", "Connection failed — check Dashboard")
        self.showBanner(err)
      }
    }
  }

  func openTerminal(for host: NdMenuHostItem, onShowDashboard: @escaping () -> Void, onClose: @escaping () -> Void) {
    if !host.sshReachable {
      onClose()
      onShowDashboard()
      return
    }
    Task { @MainActor [weak self] in
      guard let self else { return }
      let res = await self.callApi(
        method: "POST",
        path: "/api/ops/terminal",
        body: ["host_id": host.id],
        timeout: 12.0
      )
      if res?["ok"] as? Bool == true {
        onClose()
      } else {
        onClose()
        onShowDashboard()
      }
    }
  }

  func openVsCode(for host: NdMenuHostItem, onClose: @escaping () -> Void) {
    let path = host.recentVsCodePaths.first(where: { !$0.isEmpty }) ?? "/home"
    Task { @MainActor [weak self] in
      guard let self else { return }
      let res = await self.callApi(
        method: "POST",
        path: "/api/ops/vscode",
        body: ["host_id": host.id, "remote_path": path],
        timeout: 12.0
      )
      if res?["ok"] as? Bool == true {
        onClose()
      } else {
        let err = (res?["error"] as? String) ?? self.t("打开 VS Code 失败", "Failed to launch VS Code")
        self.showBanner(err)
      }
    }
  }

  func openMountInFinder(_ mount: NdMenuMountItem, onClose: @escaping () -> Void) {
    onClose()
    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: mount.localPath)
  }

  func setLaunchAtLogin(_ enabled: Bool) {
    let previous = launchAtLogin
    launchAtLogin = enabled
    Task { @MainActor [weak self] in
      guard let self else { return }
      let res = await self.callApi(
        method: "POST",
        path: "/api/settings",
        body: ["launch_at_login": enabled],
        timeout: 10.0
      )
      if let res, self.isApiSuccess(res) {
        self.applyState(res)
      } else {
        self.launchAtLogin = previous
        self.showBanner((res?["error"] as? String) ?? self.t("更新开机自启动失败", "Failed to update launch at login"))
      }
    }
  }

  func setSilentStart(_ enabled: Bool) {
    let previous = silentStart
    silentStart = enabled
    Task { @MainActor [weak self] in
      guard let self else { return }
      let res = await self.callApi(
        method: "POST",
        path: "/api/settings",
        body: ["silent_start": enabled],
        timeout: 10.0
      )
      if let res, self.isApiSuccess(res) {
        self.applyState(res)
      } else {
        self.silentStart = previous
        self.showBanner((res?["error"] as? String) ?? self.t("更新静默启动失败", "Failed to update silent start"))
      }
    }
  }
}

// MARK: - SwiftUI Menu Bar Popover (restored from original NodeDeck macOS design)

struct NdMenuBarPopoverView: View {
  @ObservedObject var client: MenuBarEngineClient
  let onOpenDashboard: () -> Void
  let onQuit: () -> Void
  let onClosePopover: () -> Void

  private let accentColor = Color(red: 0.063, green: 0.725, blue: 0.506) // #10B981
  private let onlineColor = Color(red: 0.133, green: 0.773, blue: 0.369)

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      headerSection
      Divider()

      if let banner = client.statusBanner, !banner.isEmpty {
        HStack(spacing: 6) {
          Image(systemName: "exclamationmark.triangle.fill")
            .font(.system(size: 11))
            .foregroundStyle(.orange)
          Text(banner)
            .font(.system(size: 11))
            .foregroundStyle(.primary)
            .lineLimit(2)
          Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.12))
        Divider()
      }

      if !client.remoteDesktopHosts.isEmpty {
        remoteDesktopSection
          .padding(.horizontal, 12)
          .padding(.top, 10)
          .padding(.bottom, 6)
      }

      hostsSection
        .padding(.horizontal, 12)
        .padding(.vertical, 8)

      Divider()
      footerSection
    }
    .frame(width: 356)
    .fixedSize(horizontal: false, vertical: true)
    .background(Color(nsColor: .windowBackgroundColor))
  }

  private var headerSection: some View {
    HStack(spacing: 10) {
      ZStack {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(accentColor)
        Image(systemName: "terminal.fill")
          .font(.system(size: 14, weight: .semibold))
          .foregroundStyle(.white)
      }
      .frame(width: 30, height: 30)

      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 6) {
          Text("NodeDeck")
            .font(.system(size: 13.5, weight: .semibold))
          if !client.localVirtualIp.isEmpty {
            Text(client.localVirtualIp)
              .font(.system(size: 10, design: .monospaced))
              .foregroundStyle(.secondary)
              .padding(.horizontal, 5)
              .padding(.vertical, 1)
              .background(Color.secondary.opacity(0.12))
              .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
          }
        }
        Text(
          client.t(
            "\(client.onlineCount)/\(client.hosts.count) 台在线 · \(client.mountedCount) 个已挂载",
            "\(client.onlineCount)/\(client.hosts.count) nodes · \(client.mountedCount) mounts"
          )
        )
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .lineLimit(1)
      }

      Spacer()

      Button {
        client.refresh(probeAll: true)
      } label: {
        if client.isRefreshing {
          ProgressView()
            .controlSize(.small)
            .scaleEffect(0.75)
        } else {
          Image(systemName: "arrow.clockwise")
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.secondary)
        }
      }
      .buttonStyle(.borderless)
      .help(client.t("刷新全部节点状态", "Refresh all hosts"))
      .disabled(client.isRefreshing)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 11)
  }

  private var remoteDesktopSection: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(client.t("远程桌面", "REMOTE DESKTOPS"))
        .font(.system(size: 10, weight: .semibold))
        .foregroundStyle(.secondary)

      ForEach(Array(client.remoteDesktopHosts.prefix(4))) { host in
        HStack(spacing: 9) {
          ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
              .fill(accentColor.opacity(0.15))
            Image(systemName: "play.display")
              .font(.system(size: 12.5, weight: .semibold))
              .foregroundStyle(accentColor)
          }
          .frame(width: 28, height: 28)

          VStack(alignment: .leading, spacing: 1.5) {
            Text(host.alias)
              .font(.system(size: 11.5, weight: .semibold))
              .lineLimit(1)
            Text(subtitleForRemote(host))
              .font(.system(size: 10, design: .monospaced))
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }

          Spacer()

          Button {
            client.startRemoteDesktop(
              for: host,
              secondaryDisplay: true,
              onShowDashboard: onOpenDashboard,
              onClose: onClosePopover
            )
          } label: {
            Image(systemName: "rectangle.on.rectangle")
              .font(.system(size: 10.5))
          }
          .buttonStyle(.bordered)
          .controlSize(.mini)
          .disabled(client.busyHostId != nil)
          .help(client.t("无线副屏连接 \(host.alias)", "Secondary Display to \(host.alias)"))

          Button(client.busyHostId == host.id ? client.t("连接中", "...") : client.t("连接", "Connect")) {
            client.startRemoteDesktop(
              for: host,
              secondaryDisplay: false,
              onShowDashboard: onOpenDashboard,
              onClose: onClosePopover
            )
          }
          .buttonStyle(.borderedProminent)
          .tint(accentColor)
          .controlSize(.mini)
          .disabled(client.busyHostId != nil)
        }
        .padding(.vertical, 2)
      }
    }
  }

  private func subtitleForRemote(_ host: NdMenuHostItem) -> String {
    var parts: [String] = []
    if !host.activeAddress.isEmpty {
      parts.append(host.activeAddress)
    }
    if let rtt = host.latencyMs {
      parts.append("\(Int(rtt.rounded()))ms")
    }
    return parts.joined(separator: " · ")
  }

  private var hostsSection: some View {
    VStack(alignment: .leading, spacing: 5) {
      Text(client.t("快捷主机", "QUICK HOSTS"))
        .font(.system(size: 10, weight: .semibold))
        .foregroundStyle(.secondary)

      if client.quickHosts.isEmpty {
        Text(client.t("正在同步节点列表…", "Syncing hosts…"))
          .font(.system(size: 11))
          .foregroundStyle(.tertiary)
          .padding(.vertical, 4)
      } else {
        ForEach(client.quickHosts) { host in
          let mounted = client.mountedItems(for: host)
          HStack(spacing: 8) {
            Circle()
              .fill(host.online ? onlineColor : Color.secondary.opacity(0.4))
              .frame(width: 7, height: 7)

            Text(host.alias)
              .font(.system(size: 12, weight: .medium))
              .lineLimit(1)

            if let rtt = host.latencyMs, host.online {
              Text("\(Int(rtt.rounded()))ms")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.tertiary)
            }

            Spacer()

            if let firstMount = mounted.first {
              Button {
                client.openMountInFinder(firstMount, onClose: onClosePopover)
              } label: {
                Image(systemName: "folder.fill")
                  .font(.system(size: 11))
                  .foregroundStyle(accentColor)
              }
              .buttonStyle(.borderless)
              .help(client.t("在访达中打开 \(firstMount.localPath)", "Open \(firstMount.localPath) in Finder"))
            }

            if client.hasVsCode && host.sshReachable {
              Button {
                client.openVsCode(for: host, onClose: onClosePopover)
              } label: {
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                  .font(.system(size: 10, weight: .semibold))
                  .foregroundStyle(host.recentVsCodePaths.isEmpty ? Color.secondary : Color.blue)
              }
              .buttonStyle(.borderless)
              .help(
                host.recentVsCodePaths.first.map { "VS Code: \($0)" }
                  ?? client.t("使用 VS Code Remote-SSH 连接 \(host.alias)", "Connect VS Code Remote-SSH to \(host.alias)")
              )
            }

            if host.sshReachable {
              Button {
                client.openTerminal(for: host, onShowDashboard: onOpenDashboard, onClose: onClosePopover)
              } label: {
                Image(systemName: "terminal")
                  .font(.system(size: 11))
              }
              .buttonStyle(.bordered)
              .controlSize(.mini)
              .help(client.t("打开 \(host.alias) 终端", "Terminal to \(host.alias)"))
            } else if !host.online {
              Text(client.t("离线", "Offline"))
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            }
          }
          .padding(.vertical, 2.5)
        }
      }
    }
  }

  private var footerSection: some View {
    VStack(spacing: 8) {
      HStack {
        Label(client.t("开机自启动", "Launch at Login"), systemImage: "power.circle")
          .font(.system(size: 11.5))
          .foregroundStyle(.primary)
        Spacer()
        Toggle(
          "",
          isOn: Binding(
            get: { client.launchAtLogin },
            set: { client.setLaunchAtLogin($0) }
          )
        )
        .labelsHidden()
        .toggleStyle(.switch)
        .controlSize(.mini)
      }

      HStack {
        Label(client.t("静默启动（驻留菜单栏）", "Silent Start (Menu Bar)"), systemImage: "menubar.rectangle")
          .font(.system(size: 11.5))
          .foregroundStyle(.primary)
        Spacer()
        Toggle(
          "",
          isOn: Binding(
            get: { client.silentStart },
            set: { client.setSilentStart($0) }
          )
        )
        .labelsHidden()
        .toggleStyle(.switch)
        .controlSize(.mini)
      }

      HStack(spacing: 8) {
        Button {
          onClosePopover()
          onOpenDashboard()
        } label: {
          Label(client.t("打开主面板", "Open Dashboard"), systemImage: "macwindow")
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)

        Button(role: .destructive) {
          onClosePopover()
          onQuit()
        } label: {
          Label(client.t("退出", "Quit"), systemImage: "xmark.circle")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
  }
}

// MARK: - StatusBarController

@MainActor
final class MenuBarPopoverController: NSObject, NSPopoverDelegate {
  private let statusItem: NSStatusItem
  private let popover: NSPopover
  private var hostingController: NSHostingController<NdMenuBarPopoverView>!
  private let client: MenuBarEngineClient
  private let onOpenDashboard: () -> Void
  private let onQuit: () -> Void
  private var cancellables = Set<AnyCancellable>()
  private var globalMouseMonitor: Any?
  private lazy var statusIcon: NSImage = Self.makeTemplateStatusIcon()

  init(onOpenDashboard: @escaping () -> Void, onQuit: @escaping () -> Void) {
    self.onOpenDashboard = onOpenDashboard
    self.onQuit = onQuit
    self.client = MenuBarEngineClient()
    self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    self.popover = NSPopover()
    super.init()

    statusItem.isVisible = true

    let rootView = NdMenuBarPopoverView(
      client: client,
      onOpenDashboard: onOpenDashboard,
      onQuit: onQuit,
      onClosePopover: { [weak self] in
        self?.closePopover()
      }
    )
    let controller = NSHostingController(rootView: rootView)
    if #available(macOS 13.0, *) {
      controller.sizingOptions = [.preferredContentSize]
    }
    self.hostingController = controller

    popover.contentViewController = controller
    popover.behavior = .transient
    popover.animates = true
    popover.delegate = self

    configureButton()
    bindClient()
    client.startPolling()
  }

  private func syncPopoverSize() {
    guard let controller = hostingController else { return }
    let fitting = controller.sizeThatFits(in: NSSize(width: 356, height: 700))
    let height = min(max(ceil(fitting.height), 220), 680)
    popover.contentSize = NSSize(width: 356, height: height)
  }

  func shutdown() {
    closePopover()
    client.stopPolling()
    NSStatusBar.system.removeStatusItem(statusItem)
  }

  private func configureButton() {
    guard let button = statusItem.button else { return }
    button.image = statusIcon
    button.imagePosition = .imageLeading
    button.title = ""
    button.target = self
    button.action = #selector(handleStatusBarClick(_:))
    // Use mouseDown so clicking the status item while popover is open cleanly toggles closed
    // without transient-dismiss on mouseDown + re-open on mouseUp.
    button.sendAction(on: [.leftMouseDown, .rightMouseDown])
    updateTooltip()
  }

  private func bindClient() {
    Publishers.CombineLatest4(client.$hosts, client.$mounts, client.$statusBanner, client.$isChinese)
      .receive(on: RunLoop.main)
      .sink { [weak self] _, _, _, _ in
        self?.updateTooltip()
        if self?.popover.isShown == true {
          DispatchQueue.main.async { [weak self] in
            self?.syncPopoverSize()
          }
        }
      }
      .store(in: &cancellables)
  }

  private func updateTooltip() {
    statusItem.isVisible = true
    guard let button = statusItem.button else { return }
    button.image = statusIcon
    button.title = ""
    button.toolTip = client.t(
      "NodeDeck · \(client.onlineCount)/\(client.hosts.count) 台在线 · \(client.mountedCount) 个已挂载",
      "NodeDeck · \(client.onlineCount)/\(client.hosts.count) nodes online · \(client.mountedCount) mounted"
    )
  }

  @objc private func handleStatusBarClick(_ sender: AnyObject?) {
    if popover.isShown {
      closePopover()
    } else {
      showPopover()
    }
  }

  func showPopover() {
    guard let button = statusItem.button else { return }
    client.refresh(probeAll: false)
    syncPopoverSize()
    NSApp.activate(ignoringOtherApps: true)
    popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    popover.contentViewController?.view.window?.makeKey()

    if globalMouseMonitor == nil {
      globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(
        matching: [.leftMouseDown, .rightMouseDown]
      ) { [weak self] _ in
        Task { @MainActor [weak self] in
          guard let self, self.popover.isShown else { return }
          let mouseLoc = NSEvent.mouseLocation
          if let popWin = self.popover.contentViewController?.view.window,
             popWin.frame.contains(mouseLoc)
          {
            return
          }
          if let btnWin = self.statusItem.button?.window,
             btnWin.frame.contains(mouseLoc)
          {
            return
          }
          self.closePopover()
        }
      }
    }
  }

  func closePopover() {
    if popover.isShown {
      popover.performClose(nil)
    }
    removeMouseMonitor()
  }

  func popoverDidClose(_ notification: Notification) {
    removeMouseMonitor()
  }

  private func removeMouseMonitor() {
    if let monitor = globalMouseMonitor {
      NSEvent.removeMonitor(monitor)
      globalMouseMonitor = nil
    }
  }

  /// Draws the crisp 18x18 vector NodeDeck terminal badge template icon so it is guaranteed
  /// non-nil and automatically adapts to macOS Light & Dark Menu Bars.
  static func makeTemplateStatusIcon() -> NSImage {
    let size = NSSize(width: 18, height: 18)
    let image = NSImage(size: size, flipped: false) { rect in
      NSColor.black.setStroke()
      NSColor.black.setFill()

      // Outer rounded terminal badge
      let frameRect = rect.insetBy(dx: 1.6, dy: 2.4)
      let framePath = NSBezierPath(roundedRect: frameRect, xRadius: 3.4, yRadius: 3.4)
      framePath.lineWidth = 1.55
      framePath.stroke()

      // '>' prompt chevron
      let chevron = NSBezierPath()
      chevron.move(to: NSPoint(x: 4.8, y: 11.2))
      chevron.line(to: NSPoint(x: 7.7, y: 9.0))
      chevron.line(to: NSPoint(x: 4.8, y: 6.8))
      chevron.lineWidth = 1.55
      chevron.lineCapStyle = .round
      chevron.lineJoinStyle = .round
      chevron.stroke()

      // '_' cursor bar
      let underscore = NSBezierPath()
      underscore.move(to: NSPoint(x: 9.3, y: 6.9))
      underscore.line(to: NSPoint(x: 12.8, y: 6.9))
      underscore.lineWidth = 1.55
      underscore.lineCapStyle = .round
      underscore.stroke()

      return true
    }
    image.isTemplate = true
    image.accessibilityDescription = "NodeDeck"
    return image
  }
}
