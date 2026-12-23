import AppKit
import Darwin
import Foundation
import SwiftUI

// MARK: - NSApplication Delegate & Window Lifecycle

@MainActor
final class StreamAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let config: StreamCLIConfig
    private var window: NSWindow?
    private var session: StreamSession?
    private var texturePipe: StreamTexturePipeClient?
    private var sigTermSource: DispatchSourceSignal?
    private var sigIntSource: DispatchSourceSignal?
    private var isExiting = false

    init(config: StreamCLIConfig) {
        self.config = config
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installSignalHandlers()

        if config.isTexturePipeMode {
            launchHeadlessTexturePipeSession()
            return
        }

        installMainMenu()

        let streamSession = StreamSession(config: config)
        self.session = streamSession

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 740),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = config.initialWindowTitle
        win.backgroundColor = .black
        win.collectionBehavior = [.fullScreenPrimary]
        win.center()
        win.delegate = self
        win.isReleasedWhenClosed = false

        streamSession.onWindowTitleUpdate = { [weak win] newTitle in
            win?.title = newTitle
        }
        streamSession.onRequestAppExit = { [weak self] code in
            self?.finishAndExit(code: code)
        }

        let hudView = StreamHUDView(
            session: streamSession,
            onToggleFullscreen: { [weak win] in
                win?.toggleFullScreen(nil)
            },
            onDisconnect: { [weak self] in
                self?.triggerUserShutdown()
            }
        )
        win.contentView = NSHostingView(rootView: hudView)
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = win

        if config.startFullscreen {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) { [weak win] in
                guard let win, !win.styleMask.contains(.fullScreen) else { return }
                win.toggleFullScreen(nil)
            }
        }

        streamSession.start()
    }

    private func launchHeadlessTexturePipeSession() {
        let pipe = StreamTexturePipeClient(
            port: config.texturePort,
            token: config.textureToken,
            initialWidth: config.width,
            initialHeight: config.height
        )
        do {
            try pipe.connectAndAuthenticate()
        } catch {
            fputs("[nodedeck-stream] Headless texture pipe failed: \(error)\n", stderr)
            fflush(stderr)
            finishAndExit(code: 4)
            return
        }

        self.texturePipe = pipe
        StreamStdout.writeLine(
            "[nodedeck-stream] Headless texture pipe connected on 127.0.0.1:\(config.texturePort)"
        )

        let streamSession = StreamSession(config: config, texturePipe: pipe)
        self.session = streamSession
        streamSession.onRequestAppExit = { [weak self] code in
            self?.finishAndExit(code: code)
        }
        pipe.onStopRequested = { [weak self] in
            Task { @MainActor [weak self] in
                self?.triggerUserShutdown()
            }
        }
        pipe.startReceiving()
        streamSession.start()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        triggerUserShutdown()
        return .terminateCancel
    }

    func windowDidBecomeKey(_ notification: Notification) {
        session?.handleWindowDidBecomeKey()
    }

    func windowDidResignKey(_ notification: Notification) {
        session?.handleWindowDidResignKey()
    }

    func windowWillClose(_ notification: Notification) {
        triggerUserShutdown()
    }

    private func installMainMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)

        let appMenu = NSMenu()
        let quitTitle = config.language.t("断开并退出 NodeDeck Stream", "Disconnect & Quit NodeDeck Stream")
        let quitItem = NSMenuItem(title: quitTitle, action: #selector(handleMenuQuit), keyEquivalent: "q")
        quitItem.target = self
        appMenu.addItem(quitItem)
        appMenuItem.submenu = appMenu

        NSApp.mainMenu = mainMenu
    }

    @objc private func handleMenuQuit() {
        triggerUserShutdown()
    }

    private func installSignalHandlers() {
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)

        let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSrc.setEventHandler { [weak self] in
            self?.triggerUserShutdown()
        }
        termSrc.resume()
        self.sigTermSource = termSrc

        let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSrc.setEventHandler { [weak self] in
            self?.triggerUserShutdown()
        }
        intSrc.resume()
        self.sigIntSource = intSrc
    }

    private func triggerUserShutdown() {
        guard !isExiting else { return }
        if let session {
            session.shutdown(remoteTerminated: false, errorCode: 0, exitCode: 0)
        } else {
            finishAndExit(code: 0)
        }
    }

    private func finishAndExit(code: Int32) {
        guard !isExiting else { return }
        isExiting = true
        sigTermSource?.cancel()
        sigIntSource?.cancel()
        texturePipe?.close()
        texturePipe = nil
        window?.delegate = nil
        window?.orderOut(nil)
        fflush(stdout)
        fflush(stderr)
        Darwin.exit(code)
    }
}

// MARK: - Entry Point

@main
enum NodeDeckStreamMain {
    static func main() {
        // Line-buffer stdout so FIRST_FRAME_DECODED and STATS flush immediately when piped/redirected.
        setvbuf(stdout, nil, _IOLBF, 0)
        // Never crash on broken loopback texture pipe writes.
        signal(SIGPIPE, SIG_IGN)

        switch StreamCLIParser.parse(arguments: CommandLine.arguments, includesExecutableName: true) {
        case .help(let usage):
            fputs(usage + "\n", stdout)
            fflush(stdout)
            Darwin.exit(0)
        case .error(let msg):
            fputs("Error: \(msg)\n\n", stderr)
            fputs("Run `nodedeck-stream --help` for usage.\n", stderr)
            fflush(stderr)
            Darwin.exit(2)
        case .run(let config):
            MainActor.assumeIsolated {
                let app = NSApplication.shared
                app.setActivationPolicy(config.isTexturePipeMode ? .prohibited : .regular)
                let delegate = StreamAppDelegate(config: config)
                app.delegate = delegate
                withExtendedLifetime(delegate) {
                    app.run()
                }
            }
        }
    }
}
