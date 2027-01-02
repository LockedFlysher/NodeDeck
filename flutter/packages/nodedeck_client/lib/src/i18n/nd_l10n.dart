/// Supported NodeDeck UI locales.
enum NdLocale {
  zh('zh'),
  en('en');

  const NdLocale(this.code);
  final String code;

  static NdLocale fromCode(String? raw) {
    final normalized = (raw ?? '').trim().toLowerCase();
    if (normalized.startsWith('en')) return NdLocale.en;
    return NdLocale.zh;
  }
}

/// Bilingual (zh/en) localization helper with typed strings for every screen,
/// action, status badge, and error prompt across NodeDeck v4.0.
class NdL10n {
  const NdL10n(this.locale);

  final NdLocale locale;

  bool get isZh => locale == NdLocale.zh;
  bool get isEn => locale == NdLocale.en;

  /// Picks [zh] when locale is Chinese, otherwise [en].
  String t(String zh, String en) => isZh ? zh : en;

  // Navigation & Sidebar
  String get appName => 'NodeDeck';
  String get devices => t('设备列表', 'Devices');
  String get coopRooms => t('游戏联机', 'Co-op Rooms');
  String get remoteAssist => t('远程协作', 'Remote Assist');
  String get hostAndSettings => t('本机与设置', 'Host & Settings');
  String get hostAndSettingsReady => t('本机与设置 · 已就绪', 'Host & Settings · Ready');
  String get notSignedIn => t('登录账号与自动组网', 'Sign In & Built-in Mesh');
  String get searchPlaceholder => t('搜索主机名或 IP', 'Search hosts or IPs');
  String get filterAll => t('全部', 'All');
  String get filterOnline => t('在线', 'Online');
  String get filterPaired => t('已配对', 'Paired');
  String get filterGpu => 'GPU';
  String onlineCount(int online, int total) =>
      isZh ? '$online/$total 在线' : '$online/$total online';
  String get thisDevice => t('本设备', 'This Device');
  String get localLabel => t('本机', 'Local');
  String get inUse => t('控制中', 'In Use');
  String get inUseTooltip => t(
        '该主机正在被远控中（同一主机仅允许单端控制）',
        'Host is currently in an active remote session',
      );
  String get cloudBadge => t('云端', 'Cloud');
  String get lanBadge => t('局域网', 'LAN');
  String get sshBadge => 'SSH';
  String get desktopReady => t('桌面就绪', 'Desktop');
  String get offline => t('离线', 'Offline');
  String get online => t('在线', 'Online');

  // Host Detail Tabs & Actions
  String get tabOverview => t('概览', 'Overview');
  String get tabRemote => t('远程与网络', 'Desktop & Network');
  String get tabOps => t('工作区', 'Workspace');
  String get openTerminal => t('打开终端', 'Terminal');
  String get remoteDesktop => t('远程桌面', 'Remote Desktop');
  String get streamDesktop => t('连接桌面', 'Stream Desktop');
  String get secondaryDisplay => t('无线副屏', 'Secondary Display');
  String get stopStream => t('断开连接', 'Disconnect');
  String get fileTransfer => t('文件传输', 'File Transfer');
  String get hostSettings => t('主机配置', 'Host Settings');
  String get wake => t('唤醒', 'Wake');
  String get pin => t('置顶', 'Pin');
  String get unpin => t('取消置顶', 'Unpin');
  String get edit => t('编辑', 'Edit');
  String get delete => t('删除', 'Delete');
  String get refresh => t('刷新', 'Refresh');
  String get copy => t('复制', 'Copy');
  String get copied => t('已复制', 'Copied');
  String get close => t('关闭', 'Close');
  String get cancel => t('取消', 'Cancel');
  String get confirm => t('确认', 'Confirm');
  String get save => t('保存', 'Save');
  String get saveAndApply => t('保存并生效', 'Save & Apply');
  String get addHost => t('添加设备', 'Add Device');
  String get signInAccount => t('登录账号', 'Sign In');
  String get noHostTitle => t('尚未配置设备', 'No Devices Configured');
  String get noHostSub => t(
        '自动兼容本机 ~/.ssh/config，也可登录账号自动同步名下所有组网节点。',
        'Reads ~/.ssh/config automatically, or sign in to sync all mesh nodes.',
      );
  String noHostSubFor(bool isMobile) => isMobile
      ? t(
          '手动添加主机、局域网扫码配对，或登录账号同步云端设备。',
          'Add a host manually, pair over LAN, or sign in to sync devices.',
        )
      : noHostSub;

  // Overview Telemetry
  String get resUsage => t('资源占用', 'Resource Usage');
  String get cpu => 'CPU';
  String get memory => t('内存', 'Memory');
  String get swap => 'Swap';
  String get disk => t('磁盘', 'Disk');
  String get load => t('负载', 'Load');
  String get gpuSection => t('GPU 加速卡', 'GPU Accelerators');
  String get slurmSection => t('Slurm 集群', 'Slurm Cluster');
  String get procSection => t('高负载进程', 'Top Processes');
  String get sortedByCpu => t('按 CPU 排序', 'Sorted by CPU');
  String get noMetrics => t(
        '后台将自动采集 SSH 实时监控数据；如持续无数据请检查 SSH 用户名/密钥。',
        'SSH metrics are collected automatically in the background; check SSH user/key if unavailable.',
      );
  String get connInfo => t('连接信息', 'Connection');
  String get sysInfo => t('系统信息', 'System');

  // Remote Desktop & Privacy
  String get readyConnect => t('已就绪，点击即可直连', 'Ready to connect');
  String get readyPill => t('已就绪', 'Ready');
  String get resolution => t('分辨率', 'Res');
  String get refreshRate => t('帧率', 'FPS');
  String get codec => t('视频编码', 'Codec');
  String get hwaccel => t('硬解', 'Decode');
  String get bitrate => t('码率', 'Bitrate');
  String get auto => t('自动', 'Auto');
  String get clipboardSync => t('剪贴板无感同步', 'Clipboard Sync');
  String get privacyScreen => t('隐私屏模式', 'Privacy Screen');
  String get virtualDisplay => t('独立虚拟屏', 'Isolated Virtual Display');
  String get matchClientAspect => t('自动匹配本机屏幕比例（无黑边）', 'Match Local Aspect Ratio (No Black Bars)');
  String get extendPlacement => t('副屏位置', 'Display Placement');
  String get paired => t('已配对', 'Paired');
  String get unpaired => t('未配对', 'Not Paired');
  String get pairWithPin => t('PIN 码配对', 'Pair with PIN');
  String get sunshineOffline => t('桌面服务未运行', 'Stream Service Offline');
  String get connecting => t('正在连接…', 'Connecting…');

  // Workspace / Ops
  String get vscodeTitle => 'VS Code Remote-SSH';
  String get openVscode => t('打开 VS Code', 'Open VS Code');
  String get portForwardsTitle => t('端口转发', 'Port Forwards');
  String get addForward => t('新增转发', 'Add Forward');
  String get mountsTitle => t('远程目录挂载', 'Folder Mounts');
  String get addMount => t('新增挂载', 'Add Mount');
  String get mountAction => t('挂载', 'Mount');
  String get unmountAction => t('卸载', 'Unmount');
  String get openSshConfig => t('编辑 SSH 配置', 'Edit SSH Config');
  String get openExplorer => t('打开文件管理器', 'Open Folder');

  // Local Host & Settings
  String get settingsTabHost => t('本机被控端', 'Local Host');
  String get settingsTabAccount => t('账号与组网', 'Account & Mesh');
  String get settingsTabGeneral => t('通用与更新', 'General & Updates');
  String get startHost => t('启动被控端', 'Start Host');
  String get stopHost => t('停止被控端', 'Stop Host');
  String get activateFullHost => t('一键启用完整被控能力', 'Enable Full Host Capabilities');
  String get running => t('运行中', 'Running');
  String get stopped => t('已停止', 'Stopped');
  String get accessPassword => t('被控访问密码', 'Host Access Password');
  String get regeneratePassword => t('重置密码', 'Regenerate');
  String get revokeAllClients => t('清除已授权设备', 'Revoke All');
  String get requireSameAccountPassword => t(
        '同账号设备连接时也需输入访问密码',
        'Require password even for same-account devices',
      );
  String get permissionsTitle => t('系统权限状态', 'System Permissions');
  String get routingMode => t('组网路由策略', 'Mesh Routing');
  String get latencyFirst => t('延迟优先', 'Latency First');
  String get qualityFirst => t('清晰度优先', 'Quality First');
  String get languageLabel => t('界面语言', 'Language');
  String get themeLabel => t('外观主题', 'Appearance');
  String get themeSystem => t('跟随系统', 'System');
  String get themeLight => t('浅色', 'Light');
  String get themeDark => t('深色', 'Dark');
  String get launchAtLogin => t('开机自动启动', 'Launch at Login');
  String get silentStart => t('静默启动到托盘', 'Start Minimized');
  String get autoStartHost => t('启动时自动运行被控端', 'Auto-Start Local Host');
  String get checkUpdate => t('检查更新', 'Check for Updates');
  String get installUpdate => t('一键更新', '1-Click Update');
  String get cancelUpdate => t('取消下载', 'Cancel Download');
  String get upToDate => t('已是最新版本', 'Up to date');
  String updateFound(String version) =>
      isZh ? '发现新版本 v$version · 一键更新' : 'Update v$version · 1-Click';
  String updatingProgress(String version, int pct) =>
      isZh ? '正在更新 v$version ($pct%)' : 'Updating v$version ($pct%)';
  String installingUpdate(String version) =>
      isZh ? '正在安装 v$version…' : 'Installing v$version…';
  String get quitApp => t('退出 NodeDeck', 'Quit NodeDeck');

  // Account, Co-op Rooms & Remote Assist
  String get login => t('登录', 'Sign In');
  String get register => t('注册', 'Register');
  String get logout => t('退出登录', 'Sign Out');
  String get syncAccount => t('同步节点', 'Sync Nodes');
  String get editProfile => t('编辑资料', 'Edit Profile');
  String get createRoom => t('创建房间', 'Create Room');
  String get joinRoom => t('加入房间', 'Join Room');
  String get guestJoin => t('访客免登录加入', 'Join as Guest');
  String get activateRoom => t('连接房间', 'Connect Room');
  String get deactivateRoom => t('断开房间', 'Disconnect Room');
  String get leaveRoom => t('退出房间', 'Leave Room');
  String get disbandRoom => t('解散房间', 'Disband Room');
  String get voiceChat => t('房间语音', 'Room Voice');
  String get startVoice => t('开启语音', 'Join Voice');
  String get stopVoice => t('关闭语音', 'Leave Voice');
  String get createCollab => t('发起远程协作', 'Start Remote Assist');
  String get acceptCollab => t('加入远程协作', 'Join Remote Assist');
  String get launchCollabStream => t('连接协作桌面', 'Connect to Shared Desktop');
  String get endCollab => t('结束协作', 'End Session');

  // File Transfer
  String get localFiles => t('本地文件', 'Local Files');
  String get remoteFiles => t('远程文件', 'Remote Files');
  String get upload => t('上传', 'Upload');
  String get download => t('下载', 'Download');
  String get newFolder => t('新建文件夹', 'New Folder');
  String get clearCompleted => t('清除已完成', 'Clear Finished');
  String get transferQueue => t('传输队列', 'Transfer Queue');
  String get statusQueued => t('排队中', 'Queued');
  String get statusTransferring => t('传输中', 'Transferring');
  String get statusCompleted => t('已完成', 'Completed');
  String get statusSkipped => t('已跳过', 'Skipped');
  String get statusCancelled => t('已取消', 'Cancelled');
  String get statusFailed => t('失败', 'Failed');

  // Errors & Prompts
  String get hostAuthRequiredTitle => t('需要访问密码', 'Host Password Required');
  String get hostAuthRequiredBody => t(
        '请输入目标主机的访问密码以验证身份并建立连接。',
        'Enter the target host access password to authorize this device.',
      );
  String get rememberAuthPrompt => t(
        '已验证通过，是否记住此设备的免密授权？',
        'Authorized successfully. Remember this host for future connections?',
      );
  String get hostStreamBusyTitle => t('目标主机正在被远控', 'Host Session Busy');
  String get hostStreamBusyBody => t(
        '该主机当前已有其他设备正在远程控制。继续连接将接管当前会话并断开原控制端。',
        'Another client is currently controlling this host. Continuing will take over the session.',
      );
  String get localStreamActiveTitle => t('已有活跃的远程桌面连接', 'Active Stream Running');
  String get localStreamActiveBody => t(
        '本机当前正在连接另一台远程主机，是否切换并断开当前会话？',
        'A remote desktop stream is already active. Switch to the new host?',
      );
  String get takeoverSession => t('接管会话', 'Take Over');
  String get termsTitle => t('用户协议与隐私声明', 'Terms of Service & Privacy');
  String get termsAccept => t('同意并继续', 'Accept & Continue');

  // Zero-Account LAN Discovery & 6-Digit Pairing
  String get lanPairing => t('局域网配对', 'LAN Pairing');
  String get lanPairingSubtitle => t(
        '无需登录账号，自动发现同一局域网内的 NodeDeck 设备并通过 6 位数字双向确认建立可信连接。',
        'Discover nearby NodeDeck devices on your LAN without an account and pair securely with a 6-digit mutual code.',
      );
  String lanDiscoveredCount(int count) =>
      isZh ? '已发现 $count 台局域网设备' : '$count LAN device${count == 1 ? '' : 's'} discovered';
  String get lanNoPeersTitle => t('暂未发现局域网设备', 'No LAN Devices Found Yet');
  String get lanNoPeersSub => t(
        '请确保目标设备已启动 NodeDeck 且位于同一局域网；如子网隔离了广播，可直接输入局域网 IP 配对。',
        'Make sure NodeDeck is running on the target device on the same LAN, or enter its LAN IP directly below.',
      );
  String get lanDirectIpLabel => t('手动输入局域网 IP 直连配对', 'Direct Pair by LAN IP');
  String get lanDirectIpHint => t('例如 192.168.1.100 或 10.211.55.3', 'e.g. 192.168.1.100 or 10.211.55.3');
  String get lanPairAction => t('配对', 'Pair');
  String get lanPairByIpAction => t('发起配对', 'Pair IP');
  String get lanConfirmCodeHint => t(
        '请核对目标设备屏幕上显示的 6 位确认码是否一致，并在目标设备上点击「确认配对」。',
        'Verify that the 6-digit code matches on the target device, then approve pairing there.',
      );
  String get lanWaitingApproval => t('等待对方确认配对…', 'Waiting for host confirmation…');
  String lanExpiresIn(int seconds) => isZh ? '剩余 $seconds 秒' : 'Expires in ${seconds}s';
  String get lanPairApproved => t('配对成功，设备已添加到列表', 'Paired successfully and added to devices');
  String get lanPairRejected => t('对方已拒绝此次配对请求', 'Pairing request was declined by host');
  String get lanPairExpired => t('确认码已过期，请重新发起配对', 'Pairing code expired. Please try again.');
  String get lanIncomingTitle => t('收到局域网配对请求', 'Incoming LAN Pairing Request');
  String get lanIncomingBody => t(
        '请核对以下 6 位确认码与发起设备屏幕上显示的数字完全一致后再点击确认。',
        'Confirm that the 6-digit code below matches the requesting device before approving.',
      );
  String get lanApprovePair => t('确认配对', 'Approve Pairing');
  String get lanRejectPair => t('拒绝', 'Decline');
  String get lanBackToList => t('返回列表', 'Back');
  String get lanRetryPair => t('重新发起', 'Retry');

  // Zero-SSH Persistent OS PTY Terminal
  String get ptyZeroSshBadge => 'Zero-SSH PTY';
  String get ptyLocalBadge => t('本机 PTY', 'Local PTY');
  String get ptyNewSession => t('新建会话', 'New Session');
  String get ptySystemSsh => t('系统 SSH 终端', 'System SSH');
  String get ptyCopyAll => t('复制全部', 'Copy All');
  String get ptyClearScreen => t('清屏', 'Clear');
  String get ptyBack => t('返回', 'Back');
  String get ptyConnecting => t('正在连接持久终端…', 'Connecting to persistent PTY…');
  String get ptySessionAlive => t('运行中', 'Live');
  String ptySessionExited(int? code) =>
      code == null ? t('已退出', 'Exited') : (isZh ? '已退出 ($code)' : 'Exited ($code)');
  String get ptyKeepAliveHint => t(
        '返回仅关闭窗口，远程终端会话保持后台运行',
        'Returning detaches view; remote shell stays alive in background',
      );
  String get ptyInputHint => t(
        '输入命令并按 Enter 发送（支持粘贴与中文输入），或直接点击终端画布按键…',
        'Type a command and press Enter (supports paste/IME), or click terminal canvas for raw keys…',
      );
  String get ptySend => t('发送', 'Send');
  String get ptyCloseSession => t('关闭会话', 'Close Session');

  // Lock Screen, Stream Stall Recovery, Diagnostics & QR Pairing
  String get autoLockOnDisconnect => t('远控断开后自动锁屏', 'Auto-lock screen on disconnect');
  String get autoLockOnDisconnectSub => t(
        '当远程桌面会话结束或意外断开时自动锁定本机屏幕，防止离开后桌面暴露。',
        'Automatically lock this computer when a remote desktop session disconnects.',
      );
  String get lockScreenNow => t('立即锁屏', 'Lock Screen Now');
  String get lockRemoteScreen => t('锁定远端屏幕', 'Lock Remote Screen');
  String get lockScreenTriggered => t('已锁定本机屏幕', 'Local screen locked');
  String get lockRemoteScreenTriggered => t('已发送远端锁屏指令', 'Remote screen lock command sent');
  String get remoteUpdateHost => t('远程更新被控端', 'Update Remote Host');
  String get remoteUpdateTitle => t('远程更新被控端', 'Remote Host Update');
  String get remoteUpdateConfirmTitle =>
      t('发现远端主机版本落后', 'Remote Host Behind Current Version');
  String get remoteUpdateConfirmAction =>
      t('确认并立即更新', 'Confirm & Update Now');
  String get remoteUpdateConfirmLater => t('稍后再说', 'Later');
  String get remoteUpdateLegacyBadge => t('旧版', 'Legacy');
  String get remoteUpdateOutdatedBannerTitle =>
      t('远程被控端版本落后，建议立即更新', 'Remote host is behind your version');
  String get remoteUpdateInstallBtn => t('一键远程更新', 'Update Remotely');
  String get remoteUpdateRestarting =>
      t('被控端正在静默安装并重启，等待重新上线…', 'Host is installing silently and restarting — waiting for reconnect…');
  String remoteUpdateCompleted(String ver) =>
      isZh ? '远程更新完成！已升级至 v$ver' : 'Remote update complete! Upgraded to v$ver';
  String get remoteUpdateUnsupportedHint => t(
        '该被控端版本过旧，暂不支持一键远程更新。请先在该设备升级一次至 v4.0.17 或更新版本，此后即可永久支持从任意控制端远程一键更新。',
        'This host is running an older version without remote updates. Upgrade it once to v4.0.17 or newer, and future updates can be pushed remotely from any controller.',
      );
  String get moreActions => t('更多操作', 'More Actions');

  String get diagnosticsTitle => t('诊断与性能', 'Diagnostics & Performance');
  String get uiFrameHealth => t('界面帧率健康度', 'UI Frame Health');
  String get uiFramesSlow => t('慢帧数', 'Slow Frames');
  String get uiFrameP95 => t('P95 耗时', 'P95 Frame Time');
  String get exportDiagnostics => t('导出脱敏诊断报告', 'Export Redacted Diagnostics');
  String get exportingDiagnostics => t('正在导出…', 'Exporting…');
  String diagnosticsExported(String path) =>
      isZh ? '诊断报告已保存至 $path' : 'Diagnostics exported to $path';

  String get streamStallBannerTitle =>
      t('检测到远控画面卡顿/中断', 'Remote stream stall or interruption detected');
  String get reconnectNow => t('立即重连', 'Reconnect Now');
  String get reconnectingStream => t('正在重连…', 'Reconnecting…');
  String get streamReconnectStarted => t('已发起远控画面重连', 'Stream reconnect initiated');

  String get lanPeersTabLabel => t('附近设备', 'Nearby Devices');
  String get lanQrTabLabel => t('本机二维码', 'This Device QR');
  String get lanQrCardTitle => t('扫码或复制链接快速配对本机', 'Scan QR or Copy Link to Pair This Device');
  String get lanQrCardSubtitle => t(
        '另一台同局域网设备扫描此二维码，或粘贴下方配对链接即可直接发起 6 位数字确认配对。',
        'Scan this QR code from another device on the same LAN or paste the link below to start 6-digit pairing.',
      );
  String get lanCopyPairLink => t('复制配对链接', 'Copy Pairing Link');
  String get lanPairLinkCopied => t('局域网配对链接已复制', 'LAN pairing link copied');
  String get lanDirectIpOrLinkLabel =>
      t('输入局域网 IP 或粘贴配对链接 (nodedeck://lan-pair?...)', 'Direct Pair by LAN IP or Pairing Link');
  String get lanDirectIpOrLinkHint =>
      t('例如 192.168.1.100 或 nodedeck://lan-pair?ip=...', 'e.g. 192.168.1.100 or nodedeck://lan-pair?ip=...');

  // Mobile Adaptive Navigation (3-Tab Bottom Bar)
  String get mobileTabDevices => t('设备', 'Devices');
  String get mobileTabCoop => t('协作', 'Co-op');
  String get mobileTabSettings => t('设置', 'Settings');
  String get mobileBack => t('返回', 'Back');

  // Virtual Touch / Mouse & Custom WASD Game Key Layout Editor
  String get touchGameKeyLayout => t('触控与游戏键位布局', 'Touch & Game Key Layout');
  String get keyLayoutEditorTitle => t('虚拟按键布局编辑器', 'Virtual Key Layout Editor');
  String get keyPresetWasd => t('WASD 游戏', 'WASD Game');
  String get keyPresetMoba => t('MOBA', 'MOBA');
  String get keyPresetOffice => t('办公', 'Office');
  String get keyInputModeTouch => t('触控直点', 'Direct Touch');
  String get keyInputModeTrackpad => t('触控板', 'Trackpad');
  String get keyOpacity => t('透明度', 'Opacity');
  String get keyAddButton => t('添加按键', 'Add Key');
  String get keyResetPreset => t('重置预设', 'Reset Preset');
  String get keyDoneSave => t('完成保存', 'Save & Done');
  String get keyScale => t('缩放', 'Scale');
  String get keyLabel => t('显示标签', 'Label');
  String get keyBinding => t('按键映射', 'Key Binding');
  String get keyShape => t('外形', 'Shape');
  String get keyShapeCircle => t('圆形', 'Circle');
  String get keyShapePill => t('胶囊', 'Pill');
  String get keyShapeDpad => t('方向键', 'D-Pad');
  String get keyShapeJoystick => t('摇杆', 'Joystick');
  String get keyToggleHold => t('点击切换长按', 'Toggle Hold');
  String get keyInspectorHint => t(
        '拖动任意按键调整位置，轻点按键以自定义大小、形状、映射或删除',
        'Drag any key to reposition; tap a key to customize scale, shape, binding, or delete',
      );
  String get keyLayoutSaved => t('虚拟键位布局已保存', 'Virtual key layout saved');

  // Unified In-Flutter Remote Stream Session
  String get streamSessionConnecting => t('正在建立视频画面通道…', 'Connecting video stream…');
  String get streamSessionWaitingFrame => t('等待远端首帧画面…', 'Waiting for first video frame…');
  String get streamDisplaySwitcher => t('显示器', 'Display');
  String get streamDisplayPrimary => t('主显示器', 'Primary Display');
  String get streamDisplayExtendVirtual => t('扩展虚拟副屏', 'Extend Virtual Display');
  String get streamDisplayOnlyVirtual => t('仅虚拟副屏', 'Virtual Display Only');
  String get streamDisplaySwitched => t('已切换远端显示模式', 'Remote display mode updated');
  String get streamPrivacyShort => t('隐私屏', 'Privacy');
  String get streamPrivacyEnabled => t('已开启远端隐私屏', 'Remote privacy screen enabled');
  String get streamPrivacyDisabled => t('已关闭远端隐私屏', 'Remote privacy screen disabled');
  String get streamRemoteMic => t('远程麦克风', 'Remote Mic');
  String get streamRemoteMicEnabled => t('远程麦克风已开启', 'Remote microphone active');
  String get streamRemoteMicDisabled => t('远程麦克风已关闭', 'Remote microphone stopped');
  String get streamGameKeys => t('虚拟键位', 'Game Keys');
  String get streamEditKeyLayout => t('编辑布局', 'Edit Layout');
  String get streamQuickActions => t('快捷操作', 'Quick Actions');
  String get streamCtrlAltDel => 'Ctrl+Alt+Del';
  String get streamCtrlAltDelSent => t('已发送 Ctrl+Alt+Del', 'Sent Ctrl+Alt+Del');
  String get streamSwapCmdCtrl => t('Cmd/Ctrl 互换', 'Swap Cmd / Ctrl');
  String get streamSyncClipboard => t('同步剪贴板', 'Sync Clipboard');
  String get streamClipboardSynced => t('剪贴板已同步至远端', 'Clipboard sent to remote host');
  String get streamClipboardEmpty => t('本地剪贴板为空', 'Local clipboard is empty');
  String get streamDisconnect => t('断开', 'Disconnect');
  String get streamCollapseToolbar => t('收起工具栏', 'Collapse Toolbar');
  String get streamExpandToolbar => t('展开控制栏', 'Expand Controls');
  String get streamPinToolbar => t('固定控制栏', 'Pin Controls');
  String get streamUnpinToolbar => t('取消固定（离开自动收起）', 'Unpin (Auto-hide)');
  String get streamStallOverlayTitle => t('画面停滞/连接中断', 'Stream Stalled or Interrupted');
  String get streamStallOverlayBody => t(
        '远程桌面视频帧已超时未更新，您可以立即尝试自动重连或断开当前会话。',
        'Remote video frames stopped arriving. Reconnect immediately or disconnect this session.',
      );
  String get streamDisconnectedNotice => t('远程桌面会话已断开', 'Remote desktop session disconnected');
}
