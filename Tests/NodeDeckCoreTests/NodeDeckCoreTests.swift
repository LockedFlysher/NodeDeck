import XCTest
@testable import NodeDeckCore

final class NodeDeckCoreTests: XCTestCase {
    func testDiscoversConcreteAliasesAndHostGroups() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("NodeDeckTests-\(UUID().uuidString)")
        let configDirectory = root.appendingPathComponent("config.d")
        try FileManager.default.createDirectory(
            at: configDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let mainConfig = root.appendingPathComponent("config")
        try """
        # primary hosts
        Host alpha beta
          HostName example.com

        Host *
          ServerAliveInterval 30

        Include config.d/*
        """.write(to: mainConfig, atomically: true, encoding: .utf8)

        try """
        Host gamma
          HostName 203.0.113.20
        """.write(
            to: configDirectory.appendingPathComponent("extra"),
            atomically: true,
            encoding: .utf8
        )

        let aliases = try SSHConfigParser.discoverAliases(configURL: mainConfig)
        XCTAssertEqual(aliases, ["alpha", "beta", "gamma"])

        let groups = try SSHConfigParser.discoverHostGroups(configURL: mainConfig)
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups[0].primary, "alpha")
        XCTAssertEqual(groups[0].alternates, ["beta"])
        XCTAssertEqual(groups[1].primary, "gamma")
        XCTAssertEqual(groups[1].alternates, [])
    }

    func testParsesRemoteMetricsAndDirectories() throws {
        let output = """
        SSHDECK_BEGIN
        HOSTNAME=lab-node
        OS=Ubuntu 24.04.1 LTS
        KERNEL=Linux 6.8.0
        ARCH=x86_64
        USER=operator
        HOME_DIR=/home/operator
        CANDIDATE_DIR=/home/operator/project
        CANDIDATE_DIR=/home/operator/server
        CPU_MODEL=AMD EPYC 7763
        CPU_CORES=128
        CPU_USAGE=23.5
        LOAD1=4.20
        LOAD5=3.80
        LOAD15=3.10
        UPTIME_SECONDS=259200
        MEM_TOTAL=1099511627776
        MEM_AVAILABLE=549755813888
        SWAP_TOTAL=17179869184
        SWAP_FREE=8589934592
        DISK_TOTAL=4000000000000
        DISK_USED=1000000000000
        DISK_AVAILABLE=3000000000000
        GPU=NVIDIA A800, 71, 40960, 81920, 63, 240.5, active
        GPU=AMD Radeon RX 9060 XT, 0, 57, 8144, N/A, N/A, suspended
        SLURM=1
        SLURM_NODE=cpu-40-1|cpu-40|idle|0/40/0/40|386000|(null)|cpu,40
        SLURM_NODE=cpu-40-2|cpu-40|allocated|40/0/0/40|386000|(null)|cpu,40
        SLURM_NODE=gpu-a100-1|gpu-a100|mixed|32/16/0/48|386000|gpu:a100:1|gpu,a100
        PROC=Web Content|120.5|2.4
        SCRIPT_MS=265.4
        SSHDECK_END
        """

        let metrics = try XCTUnwrap(RemoteMetricsParser.parse(output))
        XCTAssertEqual(metrics.hostname, "lab-node")
        XCTAssertEqual(metrics.homeDirectory, "/home/operator")
        XCTAssertEqual(metrics.candidateDirectories, ["/home/operator/project", "/home/operator/server"])
        XCTAssertEqual(metrics.cpuCores, 128)
        XCTAssertEqual(metrics.cpuUsage, 23.5, accuracy: 0.001)
        XCTAssertEqual(metrics.memoryFraction, 0.5, accuracy: 0.001)
        XCTAssertEqual(metrics.diskFraction, 0.25, accuracy: 0.001)
        XCTAssertEqual(metrics.gpus.count, 2)
        XCTAssertEqual(metrics.gpus[0].name, "NVIDIA A800")
        XCTAssertEqual(metrics.gpus[0].utilization, 71)
        XCTAssertFalse(metrics.gpus[0].isAMD)
        XCTAssertFalse(metrics.gpus[0].isSleeping)
        XCTAssertEqual(metrics.gpus[1].name, "AMD Radeon RX 9060 XT")
        XCTAssertTrue(metrics.gpus[1].isAMD)
        XCTAssertTrue(metrics.gpus[1].isSleeping)
        XCTAssertEqual(metrics.gpus[1].memoryTotalMB, 8144)
        XCTAssertEqual(metrics.processes.first?.name, "Web Content")
        XCTAssertEqual(try XCTUnwrap(metrics.scriptDurationMilliseconds), 265.4, accuracy: 0.01)

        let slurm = try XCTUnwrap(metrics.slurm)
        XCTAssertEqual(slurm.nodes.count, 3)
        XCTAssertEqual(slurm.idleNodeCount, 1)
        XCTAssertEqual(slurm.allocatedNodeCount, 1)
        XCTAssertEqual(slurm.mixedNodeCount, 1)
        XCTAssertEqual(slurm.idleCPUs, 56)
        XCTAssertEqual(slurm.totalCPUs, 128)
        XCTAssertEqual(
            slurm.nodes.first(where: { $0.name == "gpu-a100-1" })?.gpuDescription,
            "A100 x1"
        )
    }

    func testMountTableParsingAndHostMatching() throws {
        let mountOutput = """
        /dev/disk3s1s1 on / (apfs, sealed, local, read-only, journaled)
        //operator@192.0.2.20/Workspace on /Users/demo/STUDIO-Workspace (smbfs, nodev, nosuid, mounted by demo)
        localhost:/ on /Users/demo/GPU-NODE-project (nfs, nodev, nosuid, mounted by demo)
        localhost:/ on /Users/demo/EDGE-BOX-server (nfs, nodev, nosuid, mounted by demo)
        """

        let parsed = MountManager.parseMountTable(mountOutput)
        XCTAssertEqual(parsed.count, 3)
        XCTAssertEqual(parsed[0].fileSystemType, "smbfs")
        XCTAssertEqual(parsed[1].fileSystemType, "nfs")

        let gpuHost = SSHHost(
            alias: "gpu-node",
            alternateAliases: ["workstation-gpu-direct"],
            hostName: "127.0.0.1",
            user: "operator",
            port: 2222
        )
        XCTAssertEqual(gpuHost.routeKind, .localTunnel)

        let configs = [
            FolderMountConfig(
                hostAlias: "gpu-node",
                label: "GPU-NODE-project",
                remotePath: "/home/operator/project",
                localPath: "/Users/demo/GPU-NODE-project"
            )
        ]

        let itemsGPU = MountManager.buildItems(
            for: gpuHost,
            configs: configs,
            systemMounts: parsed
        )
        XCTAssertEqual(itemsGPU.count, 1)
        XCTAssertTrue(itemsGPU[0].isMounted)
        XCTAssertEqual(itemsGPU[0].sourceKind, .managedSFTP)

        let studioHost = SSHHost(
            alias: "ethernet-studio",
            hostName: "fe80::1234:56ff:fe78:9abc%en7",
            user: "operator",
            port: 22
        )
        XCTAssertEqual(studioHost.routeKind, .directLAN)

        let itemsStudio = MountManager.buildItems(
            for: studioHost,
            configs: configs,
            systemMounts: parsed
        )
        XCTAssertEqual(itemsStudio.count, 1)
        XCTAssertEqual(itemsStudio[0].sourceKind, .externalSystem)
        XCTAssertEqual(itemsStudio[0].fileSystemType, "SMBFS")
    }

    func testShellQuotesAliasesWithSpaces() {
        XCTAssertEqual(Shell.quote("lab"), "lab")
        XCTAssertEqual(Shell.quote("cloud (Tokyo)"), "'cloud (Tokyo)'")
        XCTAssertEqual(Shell.quote("my host"), "'my host'")
    }

    func testNetworkProbeAndBundledHostPaths() throws {
        // Bind a temporary TCP listener on loopback to verify NetworkProbe.isTCPPortOpen
        let listenFD = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listenFD, 0)
        defer { close(listenFD) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
        XCTAssertEqual(
            withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            },
            0
        )
        XCTAssertEqual(Darwin.listen(listenFD, 4), 0)

        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(listenFD, $0, &len)
            }
        }
        let openPort = Int(UInt16(bigEndian: addr.sin_port))
        XCTAssertTrue(NetworkProbe.isTCPPortOpen(host: "127.0.0.1", port: openPort, timeoutMs: 250))
        XCTAssertFalse(NetworkProbe.isTCPPortOpen(host: "127.0.0.1", port: 0, timeoutMs: 50))
        XCTAssertTrue(SunshineHostManager.bundledBinaryPath.hasSuffix("Contents/MacOS/nodedeck-host"))
    }

    func testProcessRunnerNoFDLeakAndTimeoutReaping() {
        // Run >260 invocations with stdin/stdout to verify zero FD leaks past macOS default 256 limit
        for i in 0..<280 {
            let res = ProcessRunner.run(
                executable: "/bin/cat",
                arguments: [],
                input: "hello-\(i)",
                timeout: 3
            )
            XCTAssertEqual(res.status, 0)
            XCTAssertFalse(res.timedOut)
            XCTAssertEqual(res.stdout, "hello-\(i)")
        }

        // Verify timeout kills & reaps cleanly
        let slow = ProcessRunner.run(
            executable: "/bin/sleep",
            arguments: ["10"],
            timeout: 0.25
        )
        XCTAssertTrue(slow.timedOut)

        // Verify grandchild keeping stdout open (like ssh ControlPersist) does not block ProcessRunner
        let t0 = Date()
        let bg = ProcessRunner.run(
            executable: "/bin/sh",
            arguments: ["-c", "echo ready; (sleep 5) &"],
            timeout: 4
        )
        let elapsed = Date().timeIntervalSince(t0)
        XCTAssertEqual(bg.status, 0)
        XCTAssertFalse(bg.timedOut)
        XCTAssertTrue(bg.stdout.contains("ready"))
        XCTAssertLessThan(elapsed, 1.0)
    }

    func testLaunchAtLoginPlistLifecycle() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("NodeDeckLaunchTest-\(UUID().uuidString).plist")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        XCTAssertFalse(LaunchAtLoginManager.isEnabled(plistURL: tempURL))

        try LaunchAtLoginManager.setEnabled(
            true,
            executablePath: "/Applications/NodeDeck.app/Contents/MacOS/NodeDeck",
            plistURL: tempURL
        )
        XCTAssertTrue(LaunchAtLoginManager.isEnabled(plistURL: tempURL))
        XCTAssertTrue(LaunchAtLoginManager.isSilentEnabled(plistURL: tempURL))

        let data = try Data(contentsOf: tempURL)
        let dict = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )
        XCTAssertEqual(
            dict["ProgramArguments"] as? [String],
            ["/Applications/NodeDeck.app/Contents/MacOS/NodeDeck", "--background"]
        )

        try LaunchAtLoginManager.setEnabled(
            true,
            silent: false,
            executablePath: "/Applications/NodeDeck.app/Contents/MacOS/NodeDeck",
            plistURL: tempURL
        )
        XCTAssertTrue(LaunchAtLoginManager.isEnabled(plistURL: tempURL))
        XCTAssertFalse(LaunchAtLoginManager.isSilentEnabled(plistURL: tempURL))
        let nonSilentData = try Data(contentsOf: tempURL)
        let nonSilentDict = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: nonSilentData, format: nil) as? [String: Any]
        )
        XCTAssertEqual(
            nonSilentDict["ProgramArguments"] as? [String],
            ["/Applications/NodeDeck.app/Contents/MacOS/NodeDeck"]
        )

        try LaunchAtLoginManager.setEnabled(false, plistURL: tempURL)
        XCTAssertFalse(LaunchAtLoginManager.isEnabled(plistURL: tempURL))
    }

    func testFileTransferLocalFSAndCrossPlatformPathMath() throws {
        XCTAssertEqual(FileTransferService.parentPath(of: "/Users/mac/Desktop/pics"), "/Users/mac/Desktop")
        XCTAssertEqual(FileTransferService.parentPath(of: "/Users"), "/")
        XCTAssertEqual(FileTransferService.parentPath(of: "/"), "/")
        XCTAssertEqual(FileTransferService.parentPath(of: #"C:\Users\ds\Desktop\图片"#), #"C:\Users\ds\Desktop"#)
        XCTAssertEqual(FileTransferService.parentPath(of: #"C:\Users"#), #"C:\"#)
        XCTAssertEqual(FileTransferService.parentPath(of: #"C:\"#), #"C:\"#)
        XCTAssertEqual(FileTransferService.joinPath("/home/user", "test.txt"), "/home/user/test.txt")
        XCTAssertEqual(FileTransferService.joinPath(#"C:\Users\admin"#, "a.png"), #"C:\Users\admin\a.png"#)

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NodeDeckFTTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let sub = try FileTransferService.createLocalDirectory(parent: tmpDir.path, name: "alpha")
        let sampleFile = URL(fileURLWithPath: tmpDir.path).appendingPathComponent("hello.txt")
        try "nodedeck-transfer-check".data(using: .utf8)?.write(to: sampleFile)

        let (cwd, entries) = try FileTransferService.listLocalDirectory(at: tmpDir.path)
        XCTAssertFalse(cwd.isEmpty)
        XCTAssertEqual(entries.count, 2)
        XCTAssertTrue(entries[0].isDirectory)
        XCTAssertEqual(entries[0].name, "alpha")
        XCTAssertFalse(entries[1].isDirectory)
        XCTAssertEqual(entries[1].name, "hello.txt")
        XCTAssertEqual(entries[1].size, 23)

        try FileTransferService.deleteLocalItem(at: sub)
        let (_, entriesAfter) = try FileTransferService.listLocalDirectory(at: tmpDir.path)
        XCTAssertEqual(entriesAfter.count, 1)
    }

    func testVSCodeWorkspaceParsingAndHostMatching() throws {
        let hostAlpha = SSHHost(
            alias: "alpha-gpu",
            alternateAliases: ["workstation-alpha-gpu-direct"],
            hostName: "127.0.0.1",
            user: "alice",
            port: 2222
        )
        let hostEdgeLocal = SSHHost(
            alias: "edgebox",
            alternateAliases: ["workstation-edgebox-direct"],
            hostName: "127.0.0.1",
            user: "alice",
            port: 2230
        )
        let hostEdgeWAN = SSHHost(
            alias: "workstation-edgebox",
            hostName: "203.0.113.50",
            user: "alice",
            port: 6051
        )
        let hostCloud = SSHHost(
            alias: "cloud-gateway",
            hostName: "203.0.113.50",
            user: "ubuntu",
            port: 22
        )
        let hostStorage = SSHHost(
            alias: "storage-nas",
            hostName: "203.0.113.50",
            user: "alice",
            port: 6053
        )
        let allHosts = [hostAlpha, hostEdgeLocal, hostEdgeWAN, hostCloud, hostStorage]
        let mountConfigs = [
            FolderMountConfig(
                hostAlias: "edgebox",
                label: "EDGEBOX-services",
                remotePath: "/home/alice/services",
                localPath: "/Users/demo/EDGEBOX-services"
            ),
            FolderMountConfig(
                hostAlias: "storage-nas",
                label: "STORAGE-NAS-data",
                remotePath: "/data/alice",
                localPath: "/Users/demo/STORAGE-NAS-data"
            )
        ]

        let raw1 = try XCTUnwrap(VSCodeManager.parseRemoteURI(
            "vscode-remote://ssh-remote%2Bworkstation-alpha-gpu-direct/home/alice/workspace/vision-model",
            kind: .folder,
            isOpen: true,
            isLastActive: true
        ))
        let raw2 = try XCTUnwrap(VSCodeManager.parseRemoteURI(
            "vscode-remote://ssh-remote+workstation-alpha-gpu/home/alice/workspace",
            kind: .folder,
            isOpen: false
        ))
        let raw3 = try XCTUnwrap(VSCodeManager.parseRemoteURI(
            "vscode-remote://ssh-remote+alice@203.0.113.50/home/alice/services/agent-bot",
            kind: .folder,
            isOpen: false
        ))
        let raw4 = try XCTUnwrap(VSCodeManager.parseRemoteURI(
            "vscode-remote://ssh-remote+203.0.113.50/home/ubuntu/reverse-proxy",
            kind: .folder,
            isOpen: false
        ))
        // Hex-encoded JSON: {"hostName":"cluster-4xA100"}
        let rawHex = try XCTUnwrap(VSCodeManager.parseRemoteURI(
            "vscode-remote://ssh-remote+7b22686f73744e616d65223a22636c75737465722d347841313030227d/data/alice/vision-model",
            kind: .folder
        ))
        XCTAssertEqual(rawHex.authorityHost, "cluster-4xA100")

        let itemsAlpha = VSCodeManager.buildItems(
            for: hostAlpha,
            rawEntries: [raw1, raw2, raw3, raw4],
            allHosts: allHosts,
            mountConfigs: mountConfigs
        )
        XCTAssertEqual(itemsAlpha.count, 2)
        XCTAssertEqual(itemsAlpha.first?.name, "vision-model")
        XCTAssertEqual(itemsAlpha.first?.effectiveAuthority, "workstation-alpha-gpu-direct")
        XCTAssertTrue(itemsAlpha.first?.isLastActive == true)
        XCTAssertEqual(itemsAlpha.last?.effectiveAuthority, "alpha-gpu")

        let itemsEdge = VSCodeManager.buildItems(
            for: hostEdgeLocal,
            rawEntries: [raw1, raw2, raw3, raw4],
            allHosts: allHosts,
            mountConfigs: mountConfigs
        )
        XCTAssertEqual(itemsEdge.map(\.name), ["agent-bot"])
        XCTAssertEqual(itemsEdge.first?.effectiveAuthority, "edgebox")

        let itemsCloud = VSCodeManager.buildItems(
            for: hostCloud,
            rawEntries: [raw1, raw2, raw3, raw4],
            allHosts: allHosts,
            mountConfigs: mountConfigs
        )
        XCTAssertEqual(itemsCloud.map(\.name), ["reverse-proxy"])

        let itemsStorage = VSCodeManager.buildItems(
            for: hostStorage,
            rawEntries: [raw1, raw2, raw3, raw4],
            allHosts: allHosts,
            mountConfigs: mountConfigs
        )
        XCTAssertTrue(itemsStorage.isEmpty)
    }

    func testRcloneArgumentsDisableIdleTimeout() {
        let args = MountManager.buildRcloneArguments(
            remotePath: "/srv/projects",
            localPath: "/Users/operator/GPU-projects",
            sshCommand: "/usr/bin/ssh -o BatchMode=yes gpu-node",
            volName: "GPU-projects",
            logFilePath: "/tmp/sshdeck-rclone-GPU-projects.log"
        )
        XCTAssertEqual(args.first, "nfsmount")
        if let idleIdx = args.firstIndex(of: "--sftp-idle-timeout") {
            XCTAssertEqual(args[idleIdx + 1], "0")
        } else {
            XCTFail("Expected --sftp-idle-timeout 0 in rclone nfsmount arguments")
        }
        if let vfsIdx = args.firstIndex(of: "--vfs-cache-mode") {
            XCTAssertEqual(args[vfsIdx + 1], "full")
        } else {
            XCTFail("Expected --vfs-cache-mode full")
        }
        if let dirIdx = args.firstIndex(of: "--dir-cache-time") {
            XCTAssertEqual(args[dirIdx + 1], "5m")
        } else {
            XCTFail("Expected --dir-cache-time 5m")
        }
        XCTAssertTrue(args.contains("--vfs-fast-fingerprint"))
    }

    func testSMBFirstMountConfigResolutionAndFallbackBadges() throws {
        XCTAssertEqual(
            FolderMountConfig.inferredSMBShare(from: "/home/operator/Workspace", user: "operator"),
            "Workspace"
        )
        XCTAssertEqual(
            FolderMountConfig.inferredSMBShare(from: "/home/operator/work/sub", user: "operator"),
            "home/work/sub"
        )

        // Legacy JSON without strategy/smbEndpoints decodes as .sftpOnly
        let legacyJSON = """
        [
          {
            "id": "11110000-0000-4000-8000-000000000001",
            "hostAlias": "gpu-node",
            "label": "GPU-project",
            "remotePath": "/home/operator/project",
            "localPath": "/Users/demo/GPU-project",
            "autoMount": true
          }
        ]
        """.data(using: .utf8)!
        let decodedLegacy = try JSONDecoder().decode([FolderMountConfig].self, from: legacyJSON)
        XCTAssertEqual(decodedLegacy.first?.strategy, .sftpOnly)

        let lanHost = SSHHost(
            alias: "studio",
            alternateAliases: ["ethernet-studio"],
            hostName: "203.0.113.30",
            user: "operator",
            port: 22
        )
        let smbCfg = FolderMountConfig(
            hostAlias: "studio",
            label: "STUDIO-Workspace",
            remotePath: "/home/operator/Workspace",
            localPath: "/Users/demo/STUDIO-Workspace",
            autoMount: true,
            strategy: .smbFirst,
            smbEndpoints: ["192.0.2.20", "203.0.113.30"],
            smbShare: "Workspace",
            smbUser: "operator",
            rcloneFallbackAlias: "workstation-studio"
        )

        XCTAssertEqual(
            MountManager.resolveSMBEndpoints(for: smbCfg, host: lanHost),
            ["192.0.2.20", "203.0.113.30"]
        )
        XCTAssertEqual(
            MountManager.resolveSMBShares(for: smbCfg, user: "operator"),
            ["Workspace", "home/Workspace"]
        )

        // 1. Unmounted state shows SMB3 · rclone
        let unmountedItems = MountManager.buildItems(for: lanHost, configs: [smbCfg], systemMounts: [])
        XCTAssertEqual(unmountedItems.first?.sourceKind, .managedSMB)
        XCTAssertEqual(unmountedItems.first?.fileSystemType, "SMB3 · rclone")
        XCTAssertEqual(unmountedItems.first?.remoteDescription, "//operator@192.0.2.20/Workspace")

        // 2. Mounted via native SMBFS
        let smbMounted = MountManager.parseMountTable(
            "//operator@192.0.2.20/Workspace on /Users/demo/STUDIO-Workspace (smbfs, nodev, nosuid, mounted by demo)"
        )
        let smbItems = MountManager.buildItems(for: lanHost, configs: [smbCfg], systemMounts: smbMounted)
        XCTAssertEqual(smbItems.first?.sourceKind, .managedSMB)
        XCTAssertEqual(smbItems.first?.fileSystemType, "SMBFS")
        XCTAssertTrue(smbItems.first?.isMounted == true)

        // 3. Mounted via rclone fallback (NFS)
        let rcloneMounted = MountManager.parseMountTable(
            "localhost:/ on /Users/demo/STUDIO-Workspace (nfs, nodev, nosuid, mounted by demo)"
        )
        let fallbackItems = MountManager.buildItems(for: lanHost, configs: [smbCfg], systemMounts: rcloneMounted)
        XCTAssertEqual(fallbackItems.first?.sourceKind, .managedSFTP)
        XCTAssertEqual(fallbackItems.first?.fileSystemType, "NFS (rclone)")
        XCTAssertTrue(fallbackItems.first?.isMounted == true)
    }

    func testSSHConfigEditorAddEditDelete() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nodedeck-ssh-editor-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let configURL = tempDir.appendingPathComponent("config")
        let initial = """
        # First machine
        Host alpha alpha-lan
          HostName 203.0.113.10
          User alice
          IdentityFile ~/.ssh/id_ed25519
          IPQoS none
          ControlMaster no

        # Secondary workstation
        Host beta beta-lan
          HostName 203.0.113.30
          User alice
          Port 2222
        """
        try initial.write(to: configURL, atomically: true, encoding: .utf8)

        // 1. Load draft and verify comments + extra options are preserved
        let loaded = try XCTUnwrap(SSHConfigEditor.loadDraft(for: "alpha", configURL: configURL))
        XCTAssertEqual(loaded.alias, "alpha")
        XCTAssertEqual(loaded.alternateAliases, "alpha-lan")
        XCTAssertEqual(loaded.hostName, "203.0.113.10")
        XCTAssertEqual(loaded.user, "alice")
        XCTAssertEqual(loaded.comment, "First machine")
        XCTAssertTrue(loaded.extraOptions.contains("IPQoS none"))
        XCTAssertTrue(loaded.extraOptions.contains("ControlMaster no"))

        // 2. Edit existing host in-place
        var edited = loaded
        edited.hostName = "203.0.113.100"
        edited.port = "2200"
        try SSHConfigEditor.upsertHost(edited, configURL: configURL)
        let afterEdit = try String(contentsOf: configURL, encoding: .utf8)
        XCTAssertTrue(afterEdit.contains("HostName 203.0.113.100"))
        XCTAssertTrue(afterEdit.contains("Port 2200"))
        XCTAssertTrue(afterEdit.contains("IPQoS none"))
        XCTAssertTrue(afterEdit.contains("Host beta beta-lan"))

        // 3. Add a new host
        let added = SSHHostDraft(
            alias: "new-box",
            hostName: "192.168.1.50",
            user: "ubuntu",
            port: "22",
            identityFile: "~/.ssh/id_ed25519",
            comment: "Fresh workstation"
        )
        try SSHConfigEditor.upsertHost(added, configURL: configURL)
        let groupsAfterAdd = try SSHConfigParser.discoverHostGroups(configURL: configURL)
        XCTAssertEqual(groupsAfterAdd.map(\.primary), ["alpha", "beta", "new-box"])

        // 4. Duplicate alias should be rejected
        XCTAssertThrowsError(try SSHConfigEditor.upsertHost(added, configURL: configURL))

        // 5. Delete beta and verify neighbors remain intact
        try SSHConfigEditor.deleteHost(alias: "beta", alternateAliases: ["beta-lan"], configURL: configURL)
        let afterDelete = try String(contentsOf: configURL, encoding: .utf8)
        XCTAssertFalse(afterDelete.contains("beta"))
        XCTAssertFalse(afterDelete.contains("Deceased laptop"))
        let groupsAfterDelete = try SSHConfigParser.discoverHostGroups(configURL: configURL)
        XCTAssertEqual(groupsAfterDelete.map(\.primary), ["alpha", "new-box"])
    }

    func testPortForwardConfigSpecsAndPersistence() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nodedeck-pf-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let localFwd = SSHPortForwardConfig(
            hostAlias: "gpu-node",
            label: "Jupyter",
            direction: .local,
            localHost: "127.0.0.1",
            localPort: 8888,
            remoteHost: "127.0.0.1",
            remotePort: 8888,
            autoStart: true,
            urlScheme: "http"
        )
        XCTAssertEqual(localFwd.sshForwardFlag, "-L")
        XCTAssertEqual(localFwd.sshForwardSpec, "127.0.0.1:8888:127.0.0.1:8888")
        XCTAssertEqual(localFwd.openableURLString, "http://127.0.0.1:8888")

        let remoteFwd = SSHPortForwardConfig(
            hostAlias: "gpu-node",
            label: "LocalProxy",
            direction: .remote,
            localHost: "127.0.0.1",
            localPort: 7890,
            remoteHost: "127.0.0.1",
            remotePort: 17890,
            urlScheme: ""
        )
        XCTAssertEqual(remoteFwd.sshForwardFlag, "-R")
        XCTAssertEqual(remoteFwd.sshForwardSpec, "127.0.0.1:17890:127.0.0.1:7890")
        XCTAssertNil(remoteFwd.openableURLString)

        let socksFwd = SSHPortForwardConfig(
            hostAlias: "gpu-node",
            label: "SOCKS5",
            direction: .dynamic,
            localHost: "127.0.0.1",
            localPort: 1080,
            remoteHost: "",
            remotePort: 0,
            urlScheme: ""
        )
        XCTAssertEqual(socksFwd.sshForwardFlag, "-D")
        XCTAssertEqual(socksFwd.sshForwardSpec, "127.0.0.1:1080")

        let fileURL = tempDir.appendingPathComponent("port-forwards.json")
        try PortForwardManager.saveConfigs([localFwd, remoteFwd, socksFwd], to: fileURL)
        let loaded = PortForwardManager.loadConfigs(from: fileURL)
        XCTAssertEqual(loaded, [localFwd, remoteFwd, socksFwd])
    }

    func testSunshineHostConfigPersistence() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nodedeck-sunshine-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("sunshine-hosts.json")
        let cfg = SunshineHostConfig(
            hostAlias: "gpu-node",
            address: "203.0.113.10",
            httpPort: 47989,
            httpsPort: 47984,
            serverName: "LAB-GPU",
            serverCertPEM: "-----BEGIN CERTIFICATE-----\nTEST\n-----END CERTIFICATE-----",
            isPaired: true
        )
        try SunshineClient.saveHosts([cfg], to: fileURL)
        let loaded = SunshineClient.loadSavedHosts(from: fileURL)
        XCTAssertEqual(loaded, [cfg])
        XCTAssertEqual(loaded.first?.webUIURLString, "https://203.0.113.10:47990")
    }

    func testLinuxHostProfileDigestAndPersistence() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nodedeck-host-profile-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var p1 = LinuxHostProfile(
            hostAlias: "gpu-node",
            mode: .isolatedVirtualDesktop,
            display: ":99",
            basePort: 47989,
            encoder: "nvenc",
            cudaDeviceIndex: "1",
            virtualAudioSink: true,
            clipboardSync: true,
            autoReconcileOnStart: true
        )
        let d1 = p1.configDigest
        p1.basePort = 48989
        let d2 = p1.configDigest
        XCTAssertNotEqual(d1, d2)

        let fileURL = tempDir.appendingPathComponent("host-profiles.json")
        try LinuxHostProfileManager.saveProfiles([p1], to: fileURL)
        let loaded = LinuxHostProfileManager.loadProfiles(from: fileURL)
        XCTAssertEqual(loaded, [p1])
    }

    func testClipboardSyncRejectsOversizedPayload() async {
        let huge = String(repeating: "A", count: ClipboardSyncManager.maxBytes + 128)
        do {
            try await ClipboardSyncManager.pushText(huge, to: "nonexistent-host")
            XCTFail("Expected payloadTooLarge error")
        } catch let err as ClipboardSyncError {
            if case .payloadTooLarge(let bytes) = err {
                XCTAssertGreaterThan(bytes, ClipboardSyncManager.maxBytes)
            } else {
                XCTFail("Unexpected ClipboardSyncError: \(err)")
            }
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    func testStreamRefreshRatesAndRecommendedBitrates() {
        XCTAssertEqual(StreamRefreshRate.allCases.map(\.fps), [30, 60, 120, 144, 165])
        XCTAssertEqual(StreamRefreshRate.hz120.label, "120Hz")
        XCTAssertEqual(StreamRefreshRate.hz144.clientRefreshRateX100, 14_400)
        XCTAssertEqual(StreamRefreshRate.hz165.clientRefreshRateX100, 16_500)

        XCTAssertEqual(StreamResolutionPreset(width: 2560, height: 1440), .qhd1440)
        XCTAssertEqual(StreamResolutionPreset.qhd1440.modeString(fps: 144), "2560x1440x144")
        XCTAssertEqual(StreamResolutionPreset(width: 1280, height: 720), .hd720)
        XCTAssertNil(StreamResolutionPreset(width: 800, height: 600))

        let b1080_60 = StreamQualityMath.recommendedBitrateKbps(width: 1920, height: 1080, fps: 60)
        let b1080_120 = StreamQualityMath.recommendedBitrateKbps(width: 1920, height: 1080, fps: 120)
        let b1080_144 = StreamQualityMath.recommendedBitrateKbps(width: 1920, height: 1080, fps: 144)
        let b1080_165 = StreamQualityMath.recommendedBitrateKbps(width: 1920, height: 1080, fps: 165)
        let b1440_144 = StreamQualityMath.recommendedBitrateKbps(width: 2560, height: 1440, fps: 144)
        let b4k_165 = StreamQualityMath.recommendedBitrateKbps(width: 3840, height: 2160, fps: 165)

        XCTAssertEqual(b1080_60, 20_000)
        XCTAssertLessThan(b1080_60, b1080_120)
        XCTAssertLessThan(b1080_120, b1080_144)
        XCTAssertLessThan(b1080_144, b1080_165)
        XCTAssertLessThan(b1080_144, b1440_144)
        XCTAssertLessThan(b1440_144, b4k_165)
        XCTAssertLessThanOrEqual(b4k_165, 120_000)
    }

    func testNonASCIISSHHostConnectionArgumentsAndWindowsMetricsParsing() {
        let asciiHost = SSHHost(
            alias: "DA48",
            hostName: "10.99.0.7",
            user: "Windows",
            port: 22,
            identityFile: "~/.ssh/id_ed25519"
        )
        XCTAssertFalse(asciiHost.requiresExplicitSSHDestination)
        let asciiConn = asciiHost.sshConnectionArguments(forSCP: false)
        XCTAssertTrue(asciiConn.options.isEmpty)
        XCTAssertEqual(asciiConn.destination, "DA48")
        XCTAssertEqual(asciiHost.terminalCommand, "ssh DA48")

        let cnHost = SSHHost(
            alias: "哈尔的移动电脑",
            hostName: "10.99.0.8",
            user: "86788",
            port: 2222,
            identityFile: "/Users/test/.ssh/id_ed25519",
            proxyJump: "mechrevo"
        )
        XCTAssertTrue(cnHost.requiresExplicitSSHDestination)
        let cnConn = cnHost.sshConnectionArguments(forSCP: false)
        XCTAssertEqual(cnConn.destination, "86788@10.99.0.8")
        XCTAssertEqual(cnConn.options, ["-p", "2222", "-i", "/Users/test/.ssh/id_ed25519", "-J", "mechrevo"])
        XCTAssertTrue(cnHost.terminalCommand.contains("86788@10.99.0.8"))
        XCTAssertFalse(cnHost.terminalCommand.contains("哈尔的移动电脑"))

        let scpConn = cnHost.sshConnectionArguments(forSCP: true)
        XCTAssertEqual(scpConn.options.prefix(2), ["-P", "2222"])

        let winOutput = """
        NODEDECK_BEGIN
        HOSTNAME=哈尔的移动电脑
        OS=Windows 11 专业版
        KERNEL=Windows 10.0.26100
        ARCH=AMD64
        USER=86788
        HOME_DIR=C:\\Users\\86788
        CANDIDATE_DIR=C:\\Users\\86788\\Documents
        CPU_MODEL=Intel(R) Core(TM) Ultra 5 250K Plus
        CPU_CORES=18
        CPU_USAGE=4.5
        LOAD1=0.81
        LOAD5=0
        LOAD15=0
        UPTIME_SECONDS=12345
        MEM_TOTAL=16908328960
        MEM_AVAILABLE=6622150656
        SWAP_TOTAL=0
        SWAP_FREE=0
        DISK_TOTAL=1999279050752
        DISK_USED=1724772057088
        DISK_AVAILABLE=274506993664
        GPU=AMD Radeon RX 9070 XT, N/A, N/A, 4095, N/A, N/A, active
        PROC=explorer|0.0|2.1
        NODEDECK_END
        """
        let parsed = RemoteMetricsParser.parse(winOutput)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.hostname, "哈尔的移动电脑")
        XCTAssertEqual(parsed?.osName, "Windows 11 专业版")
        XCTAssertEqual(parsed?.homeDirectory, "C:\\Users\\86788")
        XCTAssertEqual(parsed?.cpuCores, 18)

        let snap = HostSnapshot(
            host: cnHost,
            state: .online,
            metrics: parsed,
            platform: .windows,
            sshReachable: true,
            sunshineReachable: true
        )
        XCTAssertTrue(snap.supportsSSH)
        XCTAssertTrue(snap.supportsWorkspace)
        XCTAssertTrue(snap.supportsPortForward)
        XCTAssertTrue(snap.supportsFileTransfer)

        // Zero-SSH Windows host with Peer File Agent active still supports File Transfer
        let zeroSSHWin = HostSnapshot(
            host: cnHost,
            state: .online,
            metrics: nil,
            platform: .windows,
            sshReachable: false,
            sunshineReachable: true,
            fileAgentReachable: true
        )
        XCTAssertFalse(zeroSSHWin.supportsSSH)
        XCTAssertTrue(zeroSSHWin.supportsFileTransfer)
    }

    func testPeerFileAgentProtocolParityAndLocalRoundTrip() async throws {
        // 1. Cross-platform protocol parity (identical to Rust `peer_fs::tests`)
        let tok = PeerFileAgentProtocol.deriveAuthToken(networkName: "nodedeck-demo", networkSecret: "s3cr3t-mesh-key")
        XCTAssertEqual(tok.count, 64)
        XCTAssertTrue(PeerFileAgentProtocol.constantTimeEquals(tok, tok))
        XCTAssertFalse(PeerFileAgentProtocol.constantTimeEquals(tok, "0000"))
        XCTAssertEqual(PeerFileAgentProtocol.deriveAuthToken(networkName: "", networkSecret: "abc"), "")

        let existing: Set<String> = ["photo.png", "photo (1).png", "docs", ".env"]
        XCTAssertEqual(PeerFileAgentProtocol.makeNonCollidingName(originalName: "photo.png", isDirectory: false, existingNames: existing), "photo (2).png")
        XCTAssertEqual(PeerFileAgentProtocol.makeNonCollidingName(originalName: "docs", isDirectory: true, existingNames: existing), "docs (1)")
        XCTAssertEqual(PeerFileAgentProtocol.makeNonCollidingName(originalName: ".env", isDirectory: false, existingNames: existing), ".env (1)")
        XCTAssertEqual(PeerFileAgentProtocol.makeNonCollidingName(originalName: "fresh.txt", isDirectory: false, existingNames: existing), "fresh.txt")

        XCTAssertTrue(PeerFileAgentProtocol.isAllowedMeshOrLoopbackIPv4("127.0.0.1"))
        XCTAssertTrue(PeerFileAgentProtocol.isAllowedMeshOrLoopbackIPv4("10.99.0.8"))
        XCTAssertFalse(PeerFileAgentProtocol.isAllowedMeshOrLoopbackIPv4("10.100.1.2"))
        XCTAssertFalse(PeerFileAgentProtocol.isAllowedMeshOrLoopbackIPv4("192.168.1.3"))
        XCTAssertFalse(PeerFileAgentProtocol.isAllowedMeshOrLoopbackIPv4("172.16.0.5"))
        XCTAssertFalse(PeerFileAgentProtocol.isAllowedMeshOrLoopbackIPv4("8.8.8.8"))

        XCTAssertTrue(PeerFileAgentProtocol.isProtectedSecurityPath("/Users/alice/.config/nodedeck/host_access.json"))
        XCTAssertTrue(PeerFileAgentProtocol.isProtectedSecurityPath("/Users/alice/Library/Application Support/NodeDeck/sunshine_api_auth.json"))
        XCTAssertTrue(PeerFileAgentProtocol.isProtectedSecurityPath("/Users/alice/.ssh/authorized_keys"))
        XCTAssertTrue(PeerFileAgentProtocol.isProtectedSecurityPath("/Users/alice/.ssh/id_ed25519"))
        XCTAssertFalse(PeerFileAgentProtocol.isProtectedSecurityPath("/Users/alice/Documents/demo.txt"))
        XCTAssertFalse(PeerFileAgentProtocol.isProtectedSecurityPath("/Users/alice/.ssh/id_ed25519.pub"))

        // 2. Real loopback PeerFileTransferServer round-trip (auth reject, password gate, upload+progress, skip, rename, download, delete)
        let testPort = 48125
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("nd-peerfs-\(UUID().uuidString)")
        let srcDir = tmpDir.appendingPathComponent("src")
        let remoteDir = tmpDir.appendingPathComponent("remote")
        let dlDir = tmpDir.appendingPathComponent("dl")
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: remoteDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let accessMgr = HostAccessManager(fileURL: tmpDir.appendingPathComponent("host_access.json"))
        accessMgr.setRequirePasswordForSameAccount(true)
        let server = PeerFileTransferServer()
        server.setHostAccessHandlers(manager: accessMgr, certAuthorizer: { _, _, _ in true }, certRevoker: { _ in })
        server.configure(networkName: "nodedeck-demo", networkSecret: "s3cr3t-mesh-key", port: testPort)
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 150_000_000)

        let badPing = await PeerFileTransferClient.ping(host: "127.0.0.1", port: testPort, authToken: "wrong-token")
        XCTAssertNil(badPing)

        let goodPing = await PeerFileTransferClient.ping(host: "127.0.0.1", port: testPort, authToken: tok)
        XCTAssertEqual(goodPing?.ok, true)
        XCTAssertEqual(goodPing?.platform, "macos")
        XCTAssertEqual(goodPing?.auth_required, true)
        XCTAssertEqual(goodPing?.authorized, false)

        // Authorize via local host access password first
        let authResp = await PeerFileTransferClient.authorize(
            host: "127.0.0.1",
            port: testPort,
            authToken: tok,
            password: accessMgr.currentPassword,
            clientId: "test-client",
            deviceName: "TestMac",
            uniqueId: "uid-1",
            certPem: "-----BEGIN CERTIFICATE-----\nTEST\n-----END CERTIFICATE-----",
            remember: true
        )
        XCTAssertTrue(authResp.ok)
        let clientTok = try XCTUnwrap(authResp.client_token)

        let payload = Data((0..<(256 * 1024)).map { UInt8(($0 * 17 + 5) & 0xFF) })
        let sampleFile = srcDir.appendingPathComponent("sample.bin")
        try payload.write(to: sampleFile)

        final class ProgressBox: @unchecked Sendable {
            var count = 0
            var lastBytes: UInt64 = 0
        }
        let pbox = ProgressBox()
        let up1 = try await PeerFileTransferClient.uploadItem(
            host: "127.0.0.1",
            port: testPort,
            authToken: tok,
            clientToken: clientTok,
            localPath: sampleFile.path,
            remoteDir: remoteDir.path,
            conflict: .overwrite,
            onProgress: { prog in
                pbox.count += 1
                pbox.lastBytes = prog.bytesTransferred
            }
        )
        XCTAssertFalse(up1.skipped)
        XCTAssertEqual(up1.bytesTransferred, UInt64(payload.count))
        XCTAssertGreaterThanOrEqual(pbox.count, 1)
        XCTAssertEqual(pbox.lastBytes, UInt64(payload.count))

        // Conflict: skip
        let upSkip = try await PeerFileTransferClient.uploadItem(
            host: "127.0.0.1", port: testPort, authToken: tok, clientToken: clientTok,
            localPath: sampleFile.path, remoteDir: remoteDir.path, conflict: .skip
        )
        XCTAssertTrue(upSkip.skipped)

        // Conflict: rename -> sample (1).bin
        let upRename = try await PeerFileTransferClient.uploadItem(
            host: "127.0.0.1", port: testPort, authToken: tok, clientToken: clientTok,
            localPath: sampleFile.path, remoteDir: remoteDir.path, conflict: .rename
        )
        XCTAssertFalse(upRename.skipped)
        XCTAssertTrue(upRename.finalPath.hasSuffix("sample (1).bin"))

        // Download & verify byte-for-byte equality
        let dl1 = try await PeerFileTransferClient.downloadItem(
            host: "127.0.0.1", port: testPort, authToken: tok, clientToken: clientTok,
            remotePath: upRename.finalPath, localDir: dlDir.path, conflict: .overwrite
        )
        let dlBytes = try Data(contentsOf: URL(fileURLWithPath: dl1.finalPath))
        XCTAssertEqual(dlBytes, payload)
    }

    func testMergeClientCertificatesPreservesDualBootSameDeviceNameWithoutPingPong() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nodedeck-cert-merge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let stateURL = tmpDir.appendingPathComponent("host_state.json")
        let certsJSON = """
        [
          {
            "device_id": "linux-mechrevo-123bf499",
            "device_name": "mechrevo",
            "unique_id": "466a6fc9ec88e821",
            "cert_pem": "-----BEGIN CERTIFICATE-----\\nLINUXCERTDATA\\n-----END CERTIFICATE-----"
          },
          {
            "device_id": "windows-mechrevo-582dcf72",
            "device_name": "mechrevo",
            "unique_id": "c79b5bd9234b8d97",
            "cert_pem": "-----BEGIN CERTIFICATE-----\\nWINDOWSCERTDATA\\n-----END CERTIFICATE-----"
          }
        ]
        """
        let certs = try JSONDecoder().decode([ControlPlaneClientCert].self, from: Data(certsJSON.utf8))

        // First merge must add BOTH certs despite sharing device_name == "mechrevo"
        let firstChanged = SunshineHostManager.mergeClientCertificates(into: stateURL, certs: certs)
        XCTAssertTrue(firstChanged)

        // Second & third merges with identical input MUST be idempotent (changed == false, zero restart ping-pong!)
        XCTAssertFalse(SunshineHostManager.mergeClientCertificates(into: stateURL, certs: certs))
        XCTAssertFalse(SunshineHostManager.mergeClientCertificates(into: stateURL, certs: Array(certs.reversed())))

        let savedData = try Data(contentsOf: stateURL)
        let savedObj = try XCTUnwrap(JSONSerialization.jsonObject(with: savedData) as? [String: Any])
        let root = try XCTUnwrap(savedObj["root"] as? [String: Any])
        let devices = try XCTUnwrap(root["named_devices"] as? [[String: Any]])
        XCTAssertEqual(devices.count, 2)
        let savedCerts = Set(devices.compactMap { ($0["cert"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) })
        XCTAssertTrue(savedCerts.contains("-----BEGIN CERTIFICATE-----\nLINUXCERTDATA\n-----END CERTIFICATE-----"))
        XCTAssertTrue(savedCerts.contains("-----BEGIN CERTIFICATE-----\nWINDOWSCERTDATA\n-----END CERTIFICATE-----"))
    }

    func testAppUpdaterSemverChecksumAndMacOSAssetSelection() {
        XCTAssertTrue(AppUpdaterCore.isNewerVersion("v2.3.10", than: "2.3.9"))
        XCTAssertTrue(AppUpdaterCore.isNewerVersion("2.4.0", than: "2.3.9"))
        XCTAssertFalse(AppUpdaterCore.isNewerVersion("v2.3.9", than: "2.3.9"))
        XCTAssertFalse(AppUpdaterCore.isNewerVersion("2.3.8", than: "2.3.9"))

        let sums = """
        12d3619c9722ae767c0f0690c928a38c36c166ceacc1c2166c8afa6f21674cc0  NodeDeck-macos-arm64-v2.3.9.zip
        924a687c42765ed2876c8acba5aef1cd047dcf543764aa0ab042c012ec2e320f *NodeDeck-android-arm64-v2.3.9.apk
        """
        let parsed = AppUpdaterCore.parseSHA256Sums(sums)
        XCTAssertEqual(parsed["NodeDeck-macos-arm64-v2.3.9.zip"], "12d3619c9722ae767c0f0690c928a38c36c166ceacc1c2166c8afa6f21674cc0")
        XCTAssertEqual(parsed["NodeDeck-android-arm64-v2.3.9.apk"], "924a687c42765ed2876c8acba5aef1cd047dcf543764aa0ab042c012ec2e320f")

        let assets = [
            GitHubReleaseAsset(name: "NodeDeck-windows-x86_64-v2.3.10.msi", size: 100, browserDownloadUrl: "https://example.com/win.msi"),
            GitHubReleaseAsset(name: "NodeDeck-macos-arm64-v2.3.10.zip", size: 200, browserDownloadUrl: "https://example.com/mac.zip"),
            GitHubReleaseAsset(name: "NodeDeck-ios-arm64-v2.3.10.ipa", size: 300, browserDownloadUrl: "https://example.com/ios.ipa"),
        ]
        XCTAssertEqual(AppUpdaterCore.selectMacOSAsset(from: assets)?.name, "NodeDeck-macos-arm64-v2.3.10.zip")
    }

    func testWakeOnLanParsingMagicPacketAndArp() throws {
        let macBytes = try XCTUnwrap(WakeOnLan.parseMac("aa-bb-cc-dd-ee-02"))
        XCTAssertEqual(WakeOnLan.formatMac(macBytes), "AA:BB:CC:DD:EE:02")
        XCTAssertNil(WakeOnLan.parseMac("00:00:00:00:00:00"))
        XCTAssertNil(WakeOnLan.parseMac("ff:ff:ff:ff:ff:ff"))
        XCTAssertNil(WakeOnLan.parseMac("01:00:5e:00:00:01"))

        let pkt = WakeOnLan.buildMagicPacket(macBytes: macBytes)
        XCTAssertEqual(pkt.count, 102)
        XCTAssertEqual(Array(pkt.prefix(6)), [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
        for i in 0..<16 {
            let start = 6 + i * 6
            XCTAssertEqual(Array(pkt[start..<(start + 6)]), macBytes)
        }

        let arpText = "? (192.168.1.88) at 4:d4:c4:1:2:3 on en0 ifscope [ethernet]\n? (192.168.1.1) at aa:bb:cc:dd:ee:04 on en0\n"
        XCTAssertEqual(WakeOnLan.parseArpOutput(arpText, matchingIps: ["192.168.1.88"]), ["04:D4:C4:01:02:03"])
        XCTAssertEqual(
            WakeOnLan.broadcastTargets(forLanIps: ["192.168.31.12", "192.168.31.99", "127.0.0.1"]),
            ["255.255.255.255", "192.168.31.255"]
        )
        // Verify local macOS NIC discovery returns valid formatted MAC(s)
        let localMacs = WakeOnLan.discoverLocalMacAddresses()
        XCTAssertFalse(localMacs.isEmpty, "Expected at least one en* MAC on macOS")
    }

    func testSunshineResponseStatusPreservesExact503EncoderError() {
        let xml503 = """
        <?xml version="1.0" encoding="utf-8"?>
        <root status_code="503" status_message="The configured video encoder is not available on this system."><sunshine_error_code>CONFIGURED_ENCODER_UNAVAILABLE</sunshine_error_code><sunshine_error_hint>Set the video encoder to Auto.</sunshine_error_hint><gamesession>0</gamesession></root>
        """
        let parsed = SunshineClient.parseResponseStatus(xml503)
        XCTAssertEqual(parsed.statusCode, 503)
        XCTAssertTrue(parsed.statusMessage.contains("CONFIGURED_ENCODER_UNAVAILABLE"))
        XCTAssertTrue(parsed.statusMessage.contains("The configured video encoder is not available"))
        XCTAssertTrue(parsed.statusMessage.contains("Set the video encoder to Auto."))

        let xml200 = """
        <root status_code="200"><sessionUrl0>rtspenc://10.99.0.2:49010</sessionUrl0><gamesession>1</gamesession></root>
        """
        let ok = SunshineClient.parseResponseStatus(xml200)
        XCTAssertEqual(ok.statusCode, 200)
    }

    func testPeerClipboardRoundTripSinceHashAuthAndLimit() async throws {
        // Canonical SHA-256 parity check (identical across Swift, Rust, and Kotlin)
        let sample = "NodeDeck 无感剪贴板同步 🚀\nLine 2\tOK"
        let expectedHash = PeerFileAgentProtocol.clipboardHash(sample)
        XCTAssertEqual(expectedHash.count, 64)
        XCTAssertEqual(PeerFileAgentProtocol.clipboardHash(""), "")

        final class MockClipboard: @unchecked Sendable {
            private let lock = NSLock()
            private var value: String = ""
            func get() -> String {
                lock.lock(); defer { lock.unlock() }
                return value
            }
            func set(_ v: String) -> Bool {
                lock.lock(); defer { lock.unlock() }
                value = v
                return true
            }
        }
        let mock = MockClipboard()
        let tok = PeerFileAgentProtocol.deriveAuthToken(networkName: "clip-net", networkSecret: "clip-sec")
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("nd-clip-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let accessMgr = HostAccessManager(fileURL: tmpDir.appendingPathComponent("host_access.json"))
        accessMgr.setRequirePasswordForSameAccount(true)
        let server = PeerFileTransferServer()
        server.setHostAccessHandlers(manager: accessMgr, certAuthorizer: { _, _, _ in true }, certRevoker: { _ in })
        server.setClipboardHandlers(reader: { mock.get() }, writer: { mock.set($0) })
        server.configure(authToken: tok, port: 0)
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 100_000_000)
        let port = server.boundPort
        XCTAssertGreaterThan(port, 0)

        // 0. Same-account peer WITHOUT host access password MUST be rejected (HTTP 403)
        do {
            _ = try await PeerFileTransferClient.getClipboard(host: "127.0.0.1", port: port, authToken: tok)
            XCTFail("Expected HOST_AUTH_REQUIRED rejection without clientToken")
        } catch {}

        let auth = await PeerFileTransferClient.authorize(
            host: "127.0.0.1",
            port: port,
            authToken: tok,
            password: accessMgr.currentPassword,
            clientId: "clip-client",
            deviceName: "ClipMac",
            uniqueId: "clip-uid",
            certPem: "",
            remember: true
        )
        XCTAssertTrue(auth.ok)
        let clientTok = try XCTUnwrap(auth.client_token)

        // 1. Empty initial clipboard
        let emptySnap = try await PeerFileTransferClient.getClipboard(host: "127.0.0.1", port: port, authToken: tok, clientToken: clientTok)
        XCTAssertTrue(emptySnap.ok)
        XCTAssertTrue(emptySnap.empty)
        XCTAssertFalse(emptySnap.changed)
        XCTAssertEqual(emptySnap.hash, "")

        // 2. Push UTF-8 Chinese + emoji + multiline text
        let setHash = try await PeerFileTransferClient.setClipboard(host: "127.0.0.1", port: port, authToken: tok, clientToken: clientTok, text: sample)
        XCTAssertEqual(setHash, expectedHash)
        XCTAssertEqual(mock.get(), sample)

        // 3. Pull without `since` returns full text + hash
        let fullSnap = try await PeerFileTransferClient.getClipboard(host: "127.0.0.1", port: port, authToken: tok, clientToken: clientTok)
        XCTAssertTrue(fullSnap.ok)
        XCTAssertFalse(fullSnap.empty)
        XCTAssertTrue(fullSnap.changed)
        XCTAssertEqual(fullSnap.text, sample)
        XCTAssertEqual(fullSnap.hash, expectedHash)

        // 4. Pull with matching `since` returns changed=false and omits text payload
        let unchangedSnap = try await PeerFileTransferClient.getClipboard(
            host: "127.0.0.1", port: port, authToken: tok, clientToken: clientTok, sinceHash: expectedHash
        )
        XCTAssertTrue(unchangedSnap.ok)
        XCTAssertFalse(unchangedSnap.empty)
        XCTAssertFalse(unchangedSnap.changed)
        XCTAssertNil(unchangedSnap.text)
        XCTAssertEqual(unchangedSnap.hash, expectedHash)

        // 5. Reject wrong auth token
        do {
            _ = try await PeerFileTransferClient.getClipboard(host: "127.0.0.1", port: port, authToken: "bad-token", clientToken: clientTok)
            XCTFail("Expected unauthorized error")
        } catch {}

        // 6. Reject oversized (> 256 KB) clipboard text
        let oversized = String(repeating: "x", count: PeerFileAgentProtocol.maxClipboardBytes + 16)
        do {
            _ = try await PeerFileTransferClient.setClipboard(host: "127.0.0.1", port: port, authToken: tok, clientToken: clientTok, text: oversized)
            XCTFail("Expected size limit error")
        } catch {}
    }

    func testHostAccessPasswordZeroAutoTrustLifecycle() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("nd-hostauth-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        final class CertTracker: @unchecked Sendable {
            private let lock = NSLock()
            var paired: [String] = []
            var revoked: [String] = []
            func addPaired(_ pem: String) { lock.lock(); paired.append(pem); lock.unlock() }
            func addRevoked(_ pem: String) { lock.lock(); revoked.append(pem); lock.unlock() }
        }
        let tracker = CertTracker()
        let accessURL = tmpDir.appendingPathComponent("host_access.json")
        let accessMgr = HostAccessManager(fileURL: accessURL)
        accessMgr.setRequirePasswordForSameAccount(true)
        XCTAssertTrue(accessMgr.setPassword("MC-2026!", revokeExisting: true))

        let tok = PeerFileAgentProtocol.deriveAuthToken(networkName: "mc-friends", networkSecret: "lan-party")
        let server = PeerFileTransferServer()
        server.setHostAccessHandlers(
            manager: accessMgr,
            certAuthorizer: { _, _, pem in
                tracker.addPaired(pem)
                return true
            },
            certRevoker: { pem in
                tracker.addRevoked(pem)
            }
        )
        server.configure(authToken: tok, port: 0)
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 100_000_000)
        let port = server.boundPort

        // 1. Same-account friend on LAN cannot read files or clipboard without password
        let unauthPing = await PeerFileTransferClient.ping(host: "127.0.0.1", port: port, authToken: tok)
        XCTAssertEqual(unauthPing?.auth_required, true)
        XCTAssertEqual(unauthPing?.authorized, false)
        do {
            _ = try await PeerFileTransferClient.listDirectory(host: "127.0.0.1", port: port, authToken: tok, path: tmpDir.path)
            XCTFail("Unauthorized same-account peer must not browse files")
        } catch {}

        // 2. Wrong password returns WRONG_PASSWORD; 5 fails trigger RATE_LIMITED on 6th attempt
        for _ in 0..<5 {
            let bad = await PeerFileTransferClient.authorize(
                host: "127.0.0.1", port: port, authToken: tok, password: "wrong",
                clientId: "friend-pc", deviceName: "FriendPC", uniqueId: "u1", certPem: "PEM1", remember: false
            )
            XCTAssertFalse(bad.ok)
            XCTAssertEqual(bad.code, "WRONG_PASSWORD")
        }
        let limited = await PeerFileTransferClient.authorize(
            host: "127.0.0.1", port: port, authToken: tok, password: "MC-2026!",
            clientId: "friend-pc", deviceName: "FriendPC", uniqueId: "u1", certPem: "PEM1", remember: false
        )
        XCTAssertFalse(limited.ok)
        XCTAssertEqual(limited.code, "RATE_LIMITED")

        // 3. Fresh manager: correct password with remember=false issues ephemeral token & pairs ONLY this cert
        let accessMgr2 = HostAccessManager(fileURL: accessURL)
        server.setHostAccessHandlers(
            manager: accessMgr2,
            certAuthorizer: { _, _, pem in tracker.addPaired(pem); return true },
            certRevoker: { pem in tracker.addRevoked(pem) }
        )
        let oneTime = await PeerFileTransferClient.authorize(
            host: "127.0.0.1", port: port, authToken: tok, password: "MC-2026!",
            clientId: "my-mac", deviceName: "MyMac", uniqueId: "u2", certPem: "CERT_ONE_TIME", remember: false
        )
        XCTAssertTrue(oneTime.ok)
        XCTAssertEqual(oneTime.sunshine_paired, true)
        let ephemTok = try XCTUnwrap(oneTime.client_token)
        XCTAssertEqual(tracker.paired, ["CERT_ONE_TIME"])

        // Ephemeral token works while connected, then revokeSelf removes token AND Sunshine cert!
        let authPing = await PeerFileTransferClient.ping(host: "127.0.0.1", port: port, authToken: tok, clientToken: ephemTok)
        XCTAssertEqual(authPing?.authorized, true)
        let revoked = await PeerFileTransferClient.revokeSelf(host: "127.0.0.1", port: port, authToken: tok, clientToken: ephemTok)
        XCTAssertTrue(revoked)
        XCTAssertEqual(tracker.revoked, ["CERT_ONE_TIME"])
        let afterRevokePing = await PeerFileTransferClient.ping(host: "127.0.0.1", port: port, authToken: tok, clientToken: ephemTok)
        XCTAssertEqual(afterRevokePing?.authorized, false)

        // 4. Connect once -> click "记住密码" (rememberSession) -> survives reload -> password reset revokes it!
        let second = await PeerFileTransferClient.authorize(
            host: "127.0.0.1", port: port, authToken: tok, password: "MC-2026!",
            clientId: "my-mac", deviceName: "MyMac", uniqueId: "u2", certPem: "CERT_REMEMBERED", remember: false
        )
        let remTok = try XCTUnwrap(second.client_token)
        let promoted = await PeerFileTransferClient.rememberSession(host: "127.0.0.1", port: port, authToken: tok, clientToken: remTok)
        XCTAssertTrue(promoted)

        // Reload from disk: remembered client remains authorized!
        let reloaded = HostAccessManager(fileURL: accessURL)
        XCTAssertTrue(reloaded.isAuthorized(clientToken: remTok))
        // Password regeneration immediately revokes all remembered clients!
        _ = reloaded.regeneratePassword(revokeExisting: true)
        XCTAssertFalse(reloaded.isAuthorized(clientToken: remTok))
    }

    func testWindowsSSHMetricsProbeIsSelfContainedWithoutStdinReadToEnd() {
        let script = RemoteMetricsCollector.windowsMetricsScript
        let cmd = RemoteMetricsCollector.windowsMetricsRemoteCommand
        XCTAssertFalse(script.contains("ReadToEnd"), "Windows SSH probe must never block on stdin ReadToEnd()")
        XCTAssertTrue(script.contains("NODEDECK_BEGIN"))
        XCTAssertTrue(script.contains("NODEDECK_END"))
        XCTAssertTrue(script.contains("qwMemorySize"), "Must read 64-bit VRAM from registry for >4GB AMD/Intel GPUs")
        XCTAssertTrue(script.contains("GPU Adapter Memory"), "Must query live WDDM VRAM usage")
        XCTAssertLessThan(cmd.count, 7200)
        XCTAssertGreaterThan(cmd.count, 500)
    }

    func testParseNodeDeckInviteLinksAndGuestCollabModels() throws {
        let p1 = try XCTUnwrap(CoopRoomClient.parseInviteLink(
            "[nodedeck][alice][邀请你来协作][C-8K4M9P2X] https://lockedflysher.duckdns.org:8443/nodedeck-api/collab/C-8K4M9P2X"
        ))
        XCTAssertEqual(p1.kind, "collab")
        XCTAssertEqual(p1.code, "C-8K4M9P2X")
        XCTAssertEqual(p1.inviter, "alice")
        XCTAssertEqual(p1.serverUrl, "https://lockedflysher.duckdns.org:8443/nodedeck-api")

        let p2 = try XCTUnwrap(CoopRoomClient.parseInviteLink(
            "nodedeck://collab?code=C-ABCD1234&inviter=sunnypea&server=https%3A%2F%2Fexample.com%2Fnodedeck-api"
        ))
        XCTAssertEqual(p2.kind, "collab")
        XCTAssertEqual(p2.code, "C-ABCD1234")
        XCTAssertEqual(p2.inviter, "sunnypea")
        XCTAssertEqual(p2.serverUrl, "https://example.com/nodedeck-api")

        let p3 = try XCTUnwrap(CoopRoomClient.parseInviteLink("nodedeck://room?code=K7M9P2"))
        XCTAssertEqual(p3.kind, "room")
        XCTAssertEqual(p3.code, "K7M9P2")

        let p4 = try XCTUnwrap(CoopRoomClient.parseInviteLink("K7M9P2"))
        XCTAssertEqual(p4.kind, "room")
        XCTAssertEqual(p4.code, "K7M9P2")

        XCTAssertNil(CoopRoomClient.parseInviteLink("   "))
    }

    func testUniFFIRustCoreBridgeParity() throws {
        // Live Swift -> UniFFI -> Rust nodedeck-core bridge verification
        XCTAssertFalse(nodedeckCoreVersion().isEmpty)

        // EasyTier TOML generation + Zero-Trust room ACL directly from Rust core
        let roomToml = ffiBuildRoomEasytierToml(
            deviceName: "mac-client",
            roomType: "game",
            roomVirtualCidr: "10.100.1.2/24",
            roomListenPort: 11020,
            roomNetworkName: "nd-room-test",
            roomNetworkSecret: "supersecretroomkey",
            seedUri: "tcp://example.com:11010",
            devName: "",
            isHost: true,
            openPorts: [FfiRoomPortRule(port: 25565, protocol: "tcp", label: "Minecraft")],
            routingMode: "auto"
        )
        XCTAssertTrue(roomToml.contains("default_action = 2"))
        XCTAssertTrue(roomToml.contains("ports = [\"25565\"]"))
        XCTAssertTrue(roomToml.contains("udp://example.com:11010"))

        // Voice packet wire format round-trip across Swift -> Rust -> Swift
        let pcm = Data([0x10, 0x20, 0x30, 0x40])
        let encoded = ffiEncodeRoomVoicePacket(
            seq: 42,
            speaking: true,
            level: 77,
            senderName: "Alice",
            pcmUlaw: pcm
        )
        let decoded = try XCTUnwrap(ffiDecodeRoomVoicePacket(bytes: encoded))
        XCTAssertTrue(decoded.speaking)
        XCTAssertEqual(decoded.level, 77)
        XCTAssertEqual(decoded.senderName, "Alice")
        XCTAssertEqual(Data(base64Encoded: decoded.payloadB64), pcm)

        // Room subnet check & collab PIN parity
        XCTAssertTrue(ffiIsRoomMeshIp(ipStr: "10.100.1.5"))
        XCTAssertFalse(ffiIsRoomMeshIp(ipStr: "10.99.0.1"))
        let pin = SunshineClient.deriveCollabPin(roomId: "r-1", networkSecret: "sec-1", peerVirtualIp: "10.100.1.2/24")
        XCTAssertEqual(pin.count, 4)
        XCTAssertEqual(pin, SunshineClient.deriveCollabPin(roomId: "r-1", networkSecret: "sec-1", peerVirtualIp: "10.100.1.2"))

        // Semver & SHA-256 sums via Rust core
        XCTAssertTrue(AppUpdaterCore.isNewerVersion("v3.3.0", than: "3.2.5"))
        XCTAssertFalse(AppUpdaterCore.isNewerVersion("3.3.0", than: "3.3.0"))
        let sums = AppUpdaterCore.parseSHA256Sums("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa  NodeDeck.zip\n")
        XCTAssertEqual(sums["NodeDeck.zip"], String(repeating: "a", count: 64))
    }

    func testMacOSProtectedFolderPermissionErrorsAndNoSilentEmptyUpload() async throws {
        // 1. Error classifier catches Cocoa & POSIX permission errors
        let cocoaRead = NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
        let posixEperm = NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
        XCTAssertTrue(MacOSProtectedFolderAccess.isPermissionError(cocoaRead))
        XCTAssertTrue(MacOSProtectedFolderAccess.isPermissionError(posixEperm))
        XCTAssertTrue(MacOSProtectedFolderAccess.friendlyPermissionMessage(for: "/Users/test/Desktop", isRemote: false).contains("完全磁盘访问权限"))
        XCTAssertTrue(MacOSProtectedFolderAccess.friendlyPermissionMessage(for: "/Users/test/Documents", isRemote: true).contains("目标 Mac"))

        // 2. End-to-end PeerFileTransferServer + Client against chmod 000 directory & file
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("nd-perm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let lockedDir = tmpDir.appendingPathComponent("ProtectedFolder")
        try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)
        let lockedFile = tmpDir.appendingPathComponent("secret.bin")
        try Data("hello".utf8).write(to: lockedFile)
        let okDestDir = tmpDir.appendingPathComponent("Dest")
        try FileManager.default.createDirectory(at: okDestDir, withIntermediateDirectories: true)

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedDir.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedFile.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedDir.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: lockedFile.path)
            try? FileManager.default.removeItem(at: tmpDir)
        }

        // Local listLocalDirectory MUST throw typed local permissionDenied
        do {
            _ = try FileTransferService.listLocalDirectory(at: lockedDir.path)
            XCTFail("Expected permissionDenied on chmod 000 directory")
        } catch let err as FileTransferError {
            XCTAssertTrue(err.isLocalPermissionDenied, "Expected local permissionDenied, got \(err)")
            XCTAssertTrue((err.errorDescription ?? "").contains("完全磁盘访问权限"))
        }

        let tok = PeerFileAgentProtocol.deriveAuthToken(networkName: "perm-net", networkSecret: "perm-sec")
        let accessMgr = HostAccessManager(fileURL: tmpDir.appendingPathComponent("host_access.json"))
        accessMgr.setRequirePasswordForSameAccount(true)
        let server = PeerFileTransferServer()
        server.setHostAccessHandlers(manager: accessMgr, certAuthorizer: { _, _, _ in true }, certRevoker: { _ in })
        server.configure(authToken: tok, port: 0)
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 100_000_000)
        let port = server.boundPort
        XCTAssertGreaterThan(port, 0)

        let auth = await PeerFileTransferClient.authorize(
            host: "127.0.0.1", port: port, authToken: tok,
            password: accessMgr.currentPassword,
            clientId: "perm-client", deviceName: "PermMac", uniqueId: "perm-uid", certPem: "", remember: true
        )
        let clientTok = try XCTUnwrap(auth.client_token)

        // 2a. Remote list on locked folder returns typed remote permissionDenied (not generic HTTP 400!)
        do {
            _ = try await PeerFileTransferClient.listDirectory(
                host: "127.0.0.1", port: port, authToken: tok, clientToken: clientTok, path: lockedDir.path
            )
            XCTFail("Expected remote permissionDenied on /peer/v1/list")
        } catch let err as FileTransferError {
            XCTAssertTrue(err.isRemotePermissionDenied, "Expected remote permissionDenied, got \(err)")
            XCTAssertTrue((err.errorDescription ?? "").contains("完全磁盘访问权限"))
        }

        // 2b. Remote download on locked file returns typed remote permissionDenied (NEVER HTTP 404 File not found!)
        do {
            _ = try await PeerFileTransferClient.downloadItem(
                host: "127.0.0.1", port: port, authToken: tok, clientToken: clientTok,
                remotePath: lockedFile.path, localDir: okDestDir.path, conflict: .overwrite
            )
            XCTFail("Expected remote permissionDenied on /peer/v1/download")
        } catch let err as FileTransferError {
            XCTAssertTrue(err.isRemotePermissionDenied, "Expected remote permissionDenied on download, got \(err)")
        }

        // 2c. Uploading a locked local folder MUST fail fast with local permissionDenied (NEVER silently upload 0 files!)
        do {
            _ = try await PeerFileTransferClient.uploadItem(
                host: "127.0.0.1", port: port, authToken: tok, clientToken: clientTok,
                localPath: lockedDir.path, remoteDir: okDestDir.path, conflict: .overwrite
            )
            XCTFail("Expected local permissionDenied when uploading chmod 000 folder")
        } catch let err as FileTransferError {
            XCTAssertTrue(err.isLocalPermissionDenied, "Expected local permissionDenied on folder upload, got \(err)")
        }
    }

    func testSameAccountZeroPasswordAutoAuthAndTogglePersistence() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("nd-autoauth-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        final class CertTracker: @unchecked Sendable {
            private let lock = NSLock()
            var paired: [String] = []
            func add(_ pem: String) { lock.lock(); paired.append(pem); lock.unlock() }
        }
        let tracker = CertTracker()
        let accessURL = tmpDir.appendingPathComponent("host_access.json")
        let accessMgr = HostAccessManager(fileURL: accessURL)
        // Default policy MUST be same-account zero-password direct connect (requirePasswordForSameAccount == false)
        XCTAssertFalse(accessMgr.requirePasswordForSameAccount)

        let tok = PeerFileAgentProtocol.deriveAuthToken(networkName: "self-net", networkSecret: "self-secret")
        let server = PeerFileTransferServer()
        server.setHostAccessHandlers(
            manager: accessMgr,
            certAuthorizer: { _, _, pem in
                tracker.add(pem)
                return true
            },
            certRevoker: { _ in }
        )
        server.configure(authToken: tok, port: 0)
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 100_000_000)
        let port = server.boundPort
        XCTAssertGreaterThan(port, 0)

        // 1. Ping advertises auth_required=false, authorized=true, same_account_auto_trust=true
        let rawPing = await PeerFileTransferClient.ping(host: "127.0.0.1", port: port, authToken: tok)
        let ping = try XCTUnwrap(rawPing)
        XCTAssertTrue(ping.ok)
        XCTAssertEqual(ping.auth_required, false)
        XCTAssertEqual(ping.authorized, true)
        XCTAssertEqual(ping.same_account_auto_trust, true)

        // 2. PeerFS endpoints work directly with X-NodeDeck-Mesh-Auth alone (no client_token needed)
        let listed = try await PeerFileTransferClient.listDirectory(
            host: "127.0.0.1", port: port, authToken: tok, path: tmpDir.path
        )
        XCTAssertFalse(listed.cwd.isEmpty)

        // 3. POST /peer/v1/authorize accepts empty password, pairs Sunshine mTLS cert, and issues client_token
        let auth = await PeerFileTransferClient.authorize(
            host: "127.0.0.1",
            port: port,
            authToken: tok,
            password: "",
            clientId: "mac-client-1",
            deviceName: "MyMac",
            uniqueId: "uid-auto-1",
            certPem: "-----BEGIN CERTIFICATE-----\nAUTO_CERT\n-----END CERTIFICATE-----",
            remember: true
        )
        XCTAssertTrue(auth.ok)
        XCTAssertEqual(auth.sunshine_paired, true)
        XCTAssertEqual(auth.same_account_auto_trust, true)
        XCTAssertFalse((auth.client_token ?? "").isEmpty)
        XCTAssertEqual(tracker.paired.count, 1)

        // 4. Toggling requirePasswordForSameAccount = true persists across disk reload and gates PeerFS
        accessMgr.setRequirePasswordForSameAccount(true)
        let reloaded = HostAccessManager(fileURL: accessURL)
        XCTAssertTrue(reloaded.requirePasswordForSameAccount)

        let rawGatedPing = await PeerFileTransferClient.ping(host: "127.0.0.1", port: port, authToken: tok)
        let gatedPing = try XCTUnwrap(rawGatedPing)
        XCTAssertEqual(gatedPing.auth_required, true)
        XCTAssertEqual(gatedPing.authorized, false)
        XCTAssertEqual(gatedPing.same_account_auto_trust, false)
        do {
            _ = try await PeerFileTransferClient.listDirectory(host: "127.0.0.1", port: port, authToken: tok, path: tmpDir.path)
            XCTFail("Expected HOST_AUTH_REQUIRED once secondary password toggle is enabled")
        } catch {}
    }

    func testPeerFSMetricsEndpointAndZeroSSHClientConversion() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("nd-metrics-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let accessMgr = HostAccessManager(fileURL: tmpDir.appendingPathComponent("host_access.json"))
        // Even with secondary password ENABLED, GET /peer/v1/metrics MUST succeed with mesh auth token alone!
        accessMgr.setRequirePasswordForSameAccount(true)

        let tok = PeerFileAgentProtocol.deriveAuthToken(networkName: "metrics-net", networkSecret: "metrics-sec")
        let server = PeerFileTransferServer()
        server.setHostAccessHandlers(manager: accessMgr, certAuthorizer: { _, _, _ in true }, certRevoker: { _ in })
        server.configure(authToken: tok, port: 0)
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 100_000_000)
        let port = server.boundPort
        XCTAssertGreaterThan(port, 0)

        // Wrong mesh token must be rejected
        let badMetrics = await PeerFileTransferClient.getHostMetrics(host: "127.0.0.1", port: port, authToken: "wrong-mesh-token")
        XCTAssertNil(badMetrics)

        // Valid mesh token returns live macOS telemetry without needing clientToken
        let rawPeerMetrics = await PeerFileTransferClient.getHostMetrics(host: "127.0.0.1", port: port, authToken: tok)
        let peerMetrics = try XCTUnwrap(rawPeerMetrics)
        XCTAssertTrue(peerMetrics.ok)
        XCTAssertEqual(peerMetrics.os, "macos")
        XCTAssertGreaterThan(peerMetrics.cpuCores, 0)
        XCTAssertGreaterThanOrEqual(peerMetrics.cpuPercent, 0.0)
        XCTAssertLessThanOrEqual(peerMetrics.cpuPercent, 100.0)
        XCTAssertGreaterThan(peerMetrics.memTotalMB, 0)
        XCTAssertGreaterThan(peerMetrics.diskTotalGB, 0)
        XCTAssertFalse(peerMetrics.hostname.isEmpty)
        XCTAssertFalse(peerMetrics.osVersion.isEmpty)
        XCTAssertFalse(peerMetrics.kernel.isEmpty)
        XCTAssertFalse(peerMetrics.arch.isEmpty)
        XCTAssertFalse(peerMetrics.uptime.isEmpty)

        let converted = peerMetrics.toHostMetrics(fallbackHostname: "fallback-mac")
        XCTAssertEqual(converted.cpuCores, peerMetrics.cpuCores)
        XCTAssertGreaterThan(converted.memoryTotal, 0)
        XCTAssertGreaterThan(converted.diskTotal, 0)
        XCTAssertTrue(converted.osName.lowercased().contains("macos"))

        // Verify tolerant Windows PeerFS /peer/v1/metrics JSON decoding (zero-SSH Windows host)
        let winJSON = """
        {
          "ok": true,
          "os": "windows",
          "cpu_percent": 24.5,
          "cpu_cores": 16,
          "mem_used_mb": 12288,
          "mem_total_mb": 32768,
          "disk_used_pct": 45.2,
          "disk_free_gb": 512.5,
          "disk_total_gb": 935.0,
          "load_1m": 3.9,
          "load_5m": 0.0,
          "load_15m": 0.0,
          "uptime": "2d 4h 15m",
          "hostname": "WIN-GAMING",
          "os_version": "Windows 11 Pro",
          "kernel": "Windows 10.0.26100",
          "arch": "x86_64",
          "cpu_model": "AMD Ryzen 9 7950X",
          "gpus": [
            {
              "name": "NVIDIA GeForce RTX 4090",
              "utilization_pct": 12.0,
              "vram_used_mb": 2048,
              "vram_total_mb": 24576,
              "temp_c": 42,
              "power_w": 38.5
            }
          ]
        }
        """
        let decodedWin = try JSONDecoder().decode(PeerHostMetrics.self, from: Data(winJSON.utf8))
        let winHostMetrics = decodedWin.toHostMetrics()
        XCTAssertEqual(winHostMetrics.hostname, "WIN-GAMING")
        XCTAssertEqual(winHostMetrics.cpuCores, 16)
        XCTAssertEqual(winHostMetrics.cpuUsage, 24.5, accuracy: 0.01)
        XCTAssertEqual(winHostMetrics.uptimeSeconds, 2 * 86400 + 4 * 3600 + 15 * 60, accuracy: 1.0)
        XCTAssertEqual(winHostMetrics.gpus.count, 1)
        XCTAssertEqual(winHostMetrics.gpus[0].name, "NVIDIA GeForce RTX 4090")
        XCTAssertEqual(winHostMetrics.gpus[0].memoryTotalMB, 24576)
        XCTAssertEqual(winHostMetrics.gpus[0].temperatureC, 42)
    }

    func testStaleBusySessionLogDetection() {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone.current
        df.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"

        let now = Date()
        let t1 = df.string(from: now.addingTimeInterval(-60))
        let t2 = df.string(from: now.addingTimeInterval(-10))
        let tRecent = df.string(from: now.addingTimeInterval(-0.4))
        let t3 = df.string(from: now.addingTimeInterval(-3))

        // 1. Empty / startup-only log -> false
        XCTAssertFalse(SunshineHostManager.isLogShowingAllClientsDisconnected("", now: now))
        XCTAssertFalse(SunshineHostManager.isLogShowingAllClientsDisconnected(
            "[\(t1)]: Info: Configuration UI available at [https://localhost:47990]\n",
            now: now
        ))

        // 2. Active client connected (no disconnect yet) -> false
        XCTAssertFalse(SunshineHostManager.isLogShowingAllClientsDisconnected(
            "[\(t1)]: Info: CLIENT CONNECTED\n",
            now: now
        ))

        // 3. Connected then disconnected >2s ago -> stale orphaned busy session -> true!
        XCTAssertTrue(SunshineHostManager.isLogShowingAllClientsDisconnected(
            """
            [\(t1)]: Info: CLIENT CONNECTED
            [\(t2)]: Info: CLIENT DISCONNECTED
            """,
            minGraceSeconds: 2.0,
            now: now
        ))

        // 4. Disconnected within grace window (<2s) -> false (avoid racing quick reconnect)
        XCTAssertFalse(SunshineHostManager.isLogShowingAllClientsDisconnected(
            """
            [\(t1)]: Info: CLIENT CONNECTED
            [\(tRecent)]: Info: CLIENT DISCONNECTED
            """,
            minGraceSeconds: 2.0,
            now: now
        ))

        // 5. Disconnected earlier, then a NEW client connected -> false (client is active!)
        XCTAssertFalse(SunshineHostManager.isLogShowingAllClientsDisconnected(
            """
            [\(t1)]: Info: CLIENT CONNECTED
            [\(t2)]: Info: CLIENT DISCONNECTED
            [\(t3)]: Info: CLIENT CONNECTED
            """,
            minGraceSeconds: 2.0,
            now: now
        ))

        // 6. Disconnected before a fresh host boot -> false
        XCTAssertFalse(SunshineHostManager.isLogShowingAllClientsDisconnected(
            """
            [\(t1)]: Info: CLIENT CONNECTED
            [\(t2)]: Info: CLIENT DISCONNECTED
            [\(t3)]: Info: Configuration UI available at [https://localhost:47990]
            """,
            minGraceSeconds: 2.0,
            now: now
        ))
    }

    func testControlPlaneErrorHTTPStatusCodesAndRevokeIdempotency() async throws {
        // 1. Direct status code helpers & localized descriptions
        let err401 = ControlPlaneError.httpError(statusCode: 401, message: "session revoked")
        XCTAssertEqual(err401.httpStatusCode, 401)
        XCTAssertTrue(err401.isUnauthorized)
        XCTAssertFalse(err401.isNotFound)
        XCTAssertEqual(err401.errorDescription, "session revoked")

        let err404 = ControlPlaneError.httpError(statusCode: 404, message: "device not found")
        XCTAssertEqual(err404.httpStatusCode, 404)
        XCTAssertFalse(err404.isUnauthorized)
        XCTAssertTrue(err404.isNotFound)
        XCTAssertEqual(err404.errorDescription, "device not found")

        let localErr = ControlPlaneError.serverError("local failure")
        XCTAssertNil(localErr.httpStatusCode)
        XCTAssertFalse(localErr.isUnauthorized)
        XCTAssertFalse(localErr.isNotFound)
        XCTAssertEqual(localErr.errorDescription, "local failure")

        XCTAssertNil(ControlPlaneError.invalidURL.httpStatusCode)
        XCTAssertFalse(ControlPlaneError.invalidURL.isUnauthorized)
        XCTAssertFalse(ControlPlaneError.invalidURL.isNotFound)

        XCTAssertEqual(
            ControlPlaneClient.extractErrorMessage(from: Data(#"{"error":"token expired"}"#.utf8), statusCode: 401),
            "token expired"
        )
        XCTAssertEqual(
            ControlPlaneClient.extractErrorMessage(from: Data(), statusCode: 503),
            "HTTP 503"
        )

        // 2. Live loopback HTTP verification for ControlPlaneClient.revokeDevice (404 idempotent, 401 & 500 preserve statusCode)
        func runSingleHTTPStub(statusCode: Int, body: String) throws -> (port: Int, thread: Thread) {
            let listenFD = socket(AF_INET, SOCK_STREAM, 0)
            XCTAssertGreaterThanOrEqual(listenFD, 0)
            var reuse: Int32 = 1
            setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            XCTAssertEqual(bound, 0)
            XCTAssertEqual(Darwin.listen(listenFD, 2), 0)

            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(listenFD, $0, &len)
                }
            }
            let port = Int(UInt16(bigEndian: addr.sin_port))
            let t = Thread {
                defer { close(listenFD) }
                let clientFD = accept(listenFD, nil, nil)
                guard clientFD >= 0 else { return }
                defer { close(clientFD) }
                var buf = [UInt8](repeating: 0, count: 4096)
                _ = read(clientFD, &buf, buf.count)
                let bodyData = Data(body.utf8)
                let response = "HTTP/1.1 \(statusCode) Test\r\nContent-Type: application/json\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n\(body)"
                _ = response.withCString { ptr in
                    write(clientFD, ptr, strlen(ptr))
                }
            }
            t.start()
            return (port, t)
        }

        let client = ControlPlaneClient()

        // HTTP 404 -> idempotent success (does not throw)
        let stub404 = try runSingleHTTPStub(statusCode: 404, body: #"{"error":"device not found"}"#)
        try await client.revokeDevice(
            serverUrl: "http://127.0.0.1:\(stub404.port)",
            token: "tok",
            deviceId: "dev-already-gone",
            virtualIp: "10.99.0.9",
            deviceName: "old-pc"
        )

        // HTTP 401 -> preserves statusCode 401 and isUnauthorized
        let stub401 = try runSingleHTTPStub(statusCode: 401, body: #"{"error":"device revoked"}"#)
        do {
            try await client.revokeDevice(
                serverUrl: "http://127.0.0.1:\(stub401.port)",
                token: "stale-tok",
                deviceId: "dev-1"
            )
            XCTFail("Expected 401 ControlPlaneError")
        } catch let err as ControlPlaneError {
            XCTAssertEqual(err.httpStatusCode, 401)
            XCTAssertTrue(err.isUnauthorized)
            XCTAssertEqual(err.errorDescription, "device revoked")
        }

        // HTTP 500 -> preserves statusCode 500
        let stub500 = try runSingleHTTPStub(statusCode: 500, body: #"{"error":"db unavailable"}"#)
        do {
            try await client.revokeDevice(
                serverUrl: "http://127.0.0.1:\(stub500.port)",
                token: "tok",
                deviceId: "dev-1"
            )
            XCTFail("Expected 500 ControlPlaneError")
        } catch let err as ControlPlaneError {
            XCTAssertEqual(err.httpStatusCode, 500)
            XCTAssertFalse(err.isUnauthorized)
            XCTAssertFalse(err.isNotFound)
            XCTAssertEqual(err.errorDescription, "db unavailable")
        }
    }

    func testSyncedDeviceRefPersistenceAndMatching() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nd-synced-refs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let refsURL = tmpDir.appendingPathComponent("synced_account_devices.json")
        let refs = [
            SyncedDeviceRef(deviceId: "win-gaming-01", deviceName: "gaming-pc", virtualIp: "10.99.0.7"),
            SyncedDeviceRef(deviceId: "linux-lab-02", deviceName: "lab-gpu", virtualIp: "10.99.0.12")
        ]

        // 1. Persist and reload from disk
        EmbeddedEasyTierManager.saveSyncedAccountDevices(refs, to: refsURL)
        let loaded = EmbeddedEasyTierManager.loadSyncedAccountDevices(from: refsURL)
        XCTAssertEqual(loaded, refs)

        // 2. Cold-launch match by virtualIp (even with empty syncedAliases)
        let syncedHost = SSHHost(alias: "gaming-pc", hostName: "10.99.0.7", user: "alice", port: 22)
        let matchedCold = SyncedDeviceRef.match(host: syncedHost, in: loaded)
        XCTAssertEqual(matchedCold?.deviceId, "win-gaming-01")

        // 3. Survives user renaming the SSH alias while keeping the cloud virtualIp
        let renamedHost = SSHHost(alias: "my-custom-rig", hostName: "10.99.0.7", user: "alice", port: 22)
        let matchedRenamed = SyncedDeviceRef.match(host: renamedHost, in: loaded)
        XCTAssertEqual(matchedRenamed?.deviceId, "win-gaming-01")

        // 4. NEVER falsely matches a hand-written non-cloud ~/.ssh/config host solely by alias
        let handWrittenLocal = SSHHost(alias: "gaming-pc", hostName: "192.168.1.50", user: "alice", port: 22)
        XCTAssertNil(SyncedDeviceRef.match(host: handWrittenLocal, in: loaded, syncedAliases: []))

        // 5. Matches by alias ONLY when explicitly tracked in syncedAliases (e.g. cloud virtual IP reassigned)
        let readdressedTracked = SSHHost(alias: "lab-gpu", hostName: "10.99.0.99", user: "ubuntu", port: 22)
        let matchedTracked = SyncedDeviceRef.match(host: readdressedTracked, in: loaded, syncedAliases: ["lab-gpu"])
        XCTAssertEqual(matchedTracked?.deviceId, "linux-lab-02")

        // 6. Clear removes persisted file on logout
        EmbeddedEasyTierManager.clearSyncedAccountDevices(at: refsURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: refsURL.path))
        XCTAssertEqual(EmbeddedEasyTierManager.loadSyncedAccountDevices(from: refsURL), [])
    }
}
