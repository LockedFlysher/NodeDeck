import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../i18n/nd_l10n.dart';

/// Fallback app version matching workspace `Cargo.toml` and `pubspec.yaml`.
const String kNdAppVersion = '4.0.19';

/// Compares dotted semantic versions (ignoring leading `v`/`V` and prerelease suffix).
bool isVersionOlderThan(String candidate, String target) {
  final cTrim = candidate.trim();
  final tTrim = target.trim();
  if (cTrim.isEmpty || tTrim.isEmpty) return false;
  if (cTrim == '<4.0.17' || cTrim.toLowerCase() == 'legacy') return true;
  List<int> parse(String raw) {
    final cleaned = raw.trim().replaceFirst(RegExp(r'^[vV]+'), '');
    final core = cleaned.split('-').first;
    return core
        .split('.')
        .where((p) => p.isNotEmpty)
        .map((p) => int.tryParse(p) ?? 0)
        .toList();
  }

  final a = parse(cTrim);
  final b = parse(tTrim);
  if (a.isEmpty || b.isEmpty) return false;
  final n = math.max(a.length, b.length);
  for (var i = 0; i < n; i++) {
    final av = i < a.length ? a[i] : 0;
    final bv = i < b.length ? b[i] : 0;
    if (av != bv) return av < bv;
  }
  return false;
}

// ---------------------------------------------------------------------------
// JSON Parsing Helpers
// ---------------------------------------------------------------------------

String _asString(Object? v, [String fallback = '']) {
  if (v == null) return fallback;
  if (v is String) return v;
  if (v is Map || v is List) return fallback;
  return v.toString();
}

int _asInt(Object? v, [int fallback = 0]) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v.trim()) ?? fallback;
  return fallback;
}

int? _asNullableInt(Object? v) {
  if (v == null) return null;
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v.trim());
  return null;
}

double _asDouble(Object? v, [double fallback = 0.0]) {
  if (v is double) return v;
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v.trim()) ?? fallback;
  return fallback;
}

double? _asNullableDouble(Object? v) {
  if (v == null) return null;
  if (v is double) return v;
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v.trim());
  return null;
}

bool _asBool(Object? v, [bool fallback = false]) {
  if (v is bool) return v;
  if (v is num) return v != 0;
  if (v is String) {
    final s = v.trim().toLowerCase();
    if (s == 'true' || s == '1' || s == 'yes') return true;
    if (s == 'false' || s == '0' || s == 'no') return false;
  }
  return fallback;
}

Map<String, dynamic> _asMap(Object? v) {
  if (v is Map<String, dynamic>) return v;
  if (v is Map) {
    return v.map((key, value) => MapEntry(key.toString(), value));
  }
  return const <String, dynamic>{};
}

List<String> _asStringList(Object? v) {
  if (v is! List) return const <String>[];
  return v.map((e) => _asString(e)).where((s) => s.isNotEmpty).toList(growable: false);
}

List<T> _asModelList<T>(Object? v, T Function(Map<String, dynamic>) parser) {
  if (v is! List) return <T>[];
  final out = <T>[];
  for (final item in v) {
    if (item is Map) {
      out.add(parser(_asMap(item)));
    }
  }
  return out;
}

/// Matches `nodedeck_core::stream_math::recommended_bitrate_kbps` (2 Mbps steps, 4..120 Mbps).
int recommendedBitrateMbps(
  String resolution,
  int fps, {
  int nativeWidth = 1920,
  int nativeHeight = 1080,
}) {
  late int w;
  late int h;
  switch (resolution.trim().toLowerCase()) {
    case '720p':
      w = 1280;
      h = 720;
    case '1440p':
      w = 2560;
      h = 1440;
    case '4k':
      w = 3840;
      h = 2160;
    case 'native':
      w = nativeWidth.clamp(1280, 3840);
      h = nativeHeight.clamp(720, 2160);
    default:
      final parts = resolution.toLowerCase().split('x');
      if (parts.length == 2) {
        final pw = int.tryParse(parts[0].trim());
        final ph = int.tryParse(parts[1].trim());
        if (pw != null && ph != null && pw >= 800 && ph >= 600) {
          w = pw.clamp(800, 3840);
          h = ph.clamp(600, 2160);
        } else {
          w = 1920;
          h = 1080;
        }
      } else {
        w = 1920;
        h = 1080;
      }
  }
  final pxScale = (w * h) / (1920 * 1080);
  final fpsScale = math.max(fps > 0 ? fps : 60, 30) / 60.0;
  final rawKbps = 20000.0 * math.pow(pxScale, 0.72) * math.pow(fpsScale, 0.75);
  final roundedMbps = (rawKbps / 2000.0).round() * 2;
  return roundedMbps.clamp(4, 120);
}

// ---------------------------------------------------------------------------
// Core Engine State & Host Models
// ---------------------------------------------------------------------------

@immutable
class HostConfig {
  const HostConfig({
    required this.id,
    required this.alias,
    this.hostname = '',
    this.virtualIp = '',
    this.lanIp = '',
    this.lanIps = const <String>[],
    this.macAddresses = const <String>[],
    this.sshUser = '',
    this.sshPort = 22,
    this.sshPassword = '',
    this.identityFile = '',
    this.proxyJump = '',
    this.httpPort = 47989,
    this.httpsPort = 47984,
    this.hasCustomPort = false,
    this.pinned = false,
    this.source = 'manual',
    this.deviceId = '',
    this.platform = '',
    this.resolution = '1080p',
    this.fps = 60,
    this.codec = 'auto',
    this.hwaccel = 'auto',
    this.autoBitrate = true,
    this.customBitrateKbps = 25000,
    this.clipboardSync = true,
    this.privacyScreen = false,
    this.virtualDisplay = false,
    this.matchClientAspect = true,
    this.extendPlacement = 'right',
    this.recentVscodePaths = const <String>[],
  });

  final String id;
  final String alias;
  final String hostname;
  final String virtualIp;
  final String lanIp;
  final List<String> lanIps;
  final List<String> macAddresses;
  final String sshUser;
  final int sshPort;
  final String sshPassword;
  final String identityFile;
  final String proxyJump;
  final int httpPort;
  final int httpsPort;
  final bool hasCustomPort;
  final bool pinned;
  final String source; // 'account' | 'lan' | 'ssh_config' | 'manual'
  final String deviceId;
  final String platform;
  final String resolution; // '720p' | '1080p' | '1440p' | '4k' | 'native'
  final int fps;
  final String codec; // 'auto' | 'hevc' | 'h264' | 'av1'
  final String hwaccel;
  final bool autoBitrate;
  final int customBitrateKbps;
  final bool clipboardSync;
  final bool privacyScreen;
  final bool virtualDisplay;
  final bool matchClientAspect;
  final String extendPlacement; // 'right' | 'left' | 'top' | 'bottom'
  final List<String> recentVscodePaths;

  bool get isLan => source == 'lan';
  bool get isCloud => source == 'account' || (!isLan && deviceId.isNotEmpty);

  String get primaryAddress {
    if (virtualIp.isNotEmpty) return virtualIp;
    if (hostname.isNotEmpty) return hostname;
    return lanIp;
  }

  int get effectiveBitrateMbps =>
      autoBitrate ? recommendedBitrateMbps(resolution, fps) : (customBitrateKbps / 1000).round().clamp(4, 150);

  factory HostConfig.fromJson(Map<String, dynamic> json) {
    return HostConfig(
      id: _asString(json['id']),
      alias: _asString(json['alias']),
      hostname: _asString(json['hostname']),
      virtualIp: _asString(json['virtual_ip']),
      lanIp: _asString(json['lan_ip']),
      lanIps: _asStringList(json['lan_ips']),
      macAddresses: _asStringList(json['mac_addresses']),
      sshUser: _asString(json['ssh_user']),
      sshPort: _asInt(json['ssh_port'], 22),
      sshPassword: _asString(json['ssh_password']),
      identityFile: _asString(json['identity_file']),
      proxyJump: _asString(json['proxy_jump']),
      httpPort: _asInt(json['http_port'], 47989),
      httpsPort: _asInt(json['https_port'], 47984),
      hasCustomPort: _asBool(json['has_custom_port']),
      pinned: _asBool(json['pinned']),
      source: _asString(json['source'], 'manual'),
      deviceId: _asString(json['device_id']),
      platform: _asString(json['platform']),
      resolution: _asString(json['resolution'], '1080p'),
      fps: _asInt(json['fps'], 60),
      codec: _asString(json['codec'], 'auto'),
      hwaccel: _asString(json['hwaccel'], 'auto'),
      autoBitrate: _asBool(json['auto_bitrate'], true),
      customBitrateKbps: _asInt(json['custom_bitrate_kbps'], 25000),
      clipboardSync: _asBool(json['clipboard_sync'], true),
      privacyScreen: _asBool(json['privacy_screen']),
      virtualDisplay: _asBool(json['virtual_display']),
      matchClientAspect: _asBool(json['match_client_aspect'], true),
      extendPlacement: _asString(json['extend_placement'], 'right'),
      recentVscodePaths: _asStringList(json['recent_vscode_paths']),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'alias': alias,
        'hostname': hostname,
        'virtual_ip': virtualIp,
        'lan_ip': lanIp,
        'lan_ips': lanIps,
        'mac_addresses': macAddresses,
        'ssh_user': sshUser,
        'ssh_port': sshPort,
        'ssh_password': sshPassword,
        'identity_file': identityFile,
        'proxy_jump': proxyJump,
        'http_port': httpPort,
        'https_port': httpsPort,
        'has_custom_port': hasCustomPort,
        'pinned': pinned,
        'source': source,
        'device_id': deviceId,
        'platform': platform,
        'resolution': resolution,
        'fps': fps,
        'codec': codec,
        'hwaccel': hwaccel,
        'auto_bitrate': autoBitrate,
        'custom_bitrate_kbps': customBitrateKbps,
        'clipboard_sync': clipboardSync,
        'privacy_screen': privacyScreen,
        'virtual_display': virtualDisplay,
        'match_client_aspect': matchClientAspect,
        'extend_placement': extendPlacement,
        'recent_vscode_paths': recentVscodePaths,
      };

  HostConfig copyWith({
    String? id,
    String? alias,
    String? hostname,
    String? virtualIp,
    String? lanIp,
    List<String>? lanIps,
    List<String>? macAddresses,
    String? sshUser,
    int? sshPort,
    String? sshPassword,
    String? identityFile,
    String? proxyJump,
    int? httpPort,
    int? httpsPort,
    bool? hasCustomPort,
    bool? pinned,
    String? source,
    String? deviceId,
    String? platform,
    String? resolution,
    int? fps,
    String? codec,
    String? hwaccel,
    bool? autoBitrate,
    int? customBitrateKbps,
    bool? clipboardSync,
    bool? privacyScreen,
    bool? virtualDisplay,
    bool? matchClientAspect,
    String? extendPlacement,
    List<String>? recentVscodePaths,
  }) {
    return HostConfig(
      id: id ?? this.id,
      alias: alias ?? this.alias,
      hostname: hostname ?? this.hostname,
      virtualIp: virtualIp ?? this.virtualIp,
      lanIp: lanIp ?? this.lanIp,
      lanIps: lanIps ?? this.lanIps,
      macAddresses: macAddresses ?? this.macAddresses,
      sshUser: sshUser ?? this.sshUser,
      sshPort: sshPort ?? this.sshPort,
      sshPassword: sshPassword ?? this.sshPassword,
      identityFile: identityFile ?? this.identityFile,
      proxyJump: proxyJump ?? this.proxyJump,
      httpPort: httpPort ?? this.httpPort,
      httpsPort: httpsPort ?? this.httpsPort,
      hasCustomPort: hasCustomPort ?? this.hasCustomPort,
      pinned: pinned ?? this.pinned,
      source: source ?? this.source,
      deviceId: deviceId ?? this.deviceId,
      platform: platform ?? this.platform,
      resolution: resolution ?? this.resolution,
      fps: fps ?? this.fps,
      codec: codec ?? this.codec,
      hwaccel: hwaccel ?? this.hwaccel,
      autoBitrate: autoBitrate ?? this.autoBitrate,
      customBitrateKbps: customBitrateKbps ?? this.customBitrateKbps,
      clipboardSync: clipboardSync ?? this.clipboardSync,
      privacyScreen: privacyScreen ?? this.privacyScreen,
      virtualDisplay: virtualDisplay ?? this.virtualDisplay,
      matchClientAspect: matchClientAspect ?? this.matchClientAspect,
      extendPlacement: extendPlacement ?? this.extendPlacement,
      recentVscodePaths: recentVscodePaths ?? this.recentVscodePaths,
    );
  }
}

@immutable
class GpuMetric {
  const GpuMetric({
    this.index = 0,
    this.vendor = '',
    this.name = '',
    this.utilizationPct = 0.0,
    this.memoryUsedMb = 0.0,
    this.memoryTotalMb = 0.0,
    this.temperatureC,
    this.powerWatts,
    this.state = '',
  });

  final int index;
  final String vendor;
  final String name;
  final double utilizationPct;
  final double memoryUsedMb;
  final double memoryTotalMb;
  final double? temperatureC;
  final double? powerWatts;
  final String state;

  double get utilFraction => (utilizationPct / 100.0).clamp(0.0, 1.0);
  double get vramFraction =>
      memoryTotalMb > 0 ? (memoryUsedMb / memoryTotalMb).clamp(0.0, 1.0) : 0.0;
  bool get isAmd =>
      vendor.toLowerCase().contains('amd') || name.toLowerCase().contains('radeon') || name.toLowerCase().contains('amd');

  factory GpuMetric.fromJson(Map<String, dynamic> json) {
    return GpuMetric(
      index: _asInt(json['index']),
      vendor: _asString(json['vendor']),
      name: _asString(json['name']),
      utilizationPct: _asDouble(json['utilization_pct']),
      memoryUsedMb: _asDouble(json['memory_used_mb']),
      memoryTotalMb: _asDouble(json['memory_total_mb']),
      temperatureC: _asNullableDouble(json['temperature_c']),
      powerWatts: _asNullableDouble(json['power_watts']),
      state: _asString(json['state']),
    );
  }
}

@immutable
class SlurmNode {
  const SlurmNode({
    this.name = '',
    this.partition = '',
    this.state = '',
    this.cpusAlloc = 0,
    this.cpusTotal = 0,
    this.memoryMb = 0,
    this.gres = '',
  });

  final String name;
  final String partition;
  final String state;
  final int cpusAlloc;
  final int cpusTotal;
  final int memoryMb;
  final String gres;

  bool get isIdle => state.toLowerCase().contains('idle');

  factory SlurmNode.fromJson(Map<String, dynamic> json) {
    return SlurmNode(
      name: _asString(json['name']),
      partition: _asString(json['partition']),
      state: _asString(json['state']),
      cpusAlloc: _asInt(json['cpus_alloc']),
      cpusTotal: _asInt(json['cpus_total']),
      memoryMb: _asInt(json['memory_mb']),
      gres: _asString(json['gres']),
    );
  }
}

@immutable
class TopProcess {
  const TopProcess({
    this.pid = 0,
    this.user = '',
    this.cpuPct = 0.0,
    this.memPct = 0.0,
    this.command = '',
  });

  final int pid;
  final String user;
  final double cpuPct;
  final double memPct;
  final String command;

  factory TopProcess.fromJson(Map<String, dynamic> json) {
    return TopProcess(
      pid: _asInt(json['pid']),
      user: _asString(json['user']),
      cpuPct: _asDouble(json['cpu_pct']),
      memPct: _asDouble(json['mem_pct']),
      command: _asString(json['command']),
    );
  }
}

@immutable
class HostMetrics {
  const HostMetrics({
    this.osName = '',
    this.kernel = '',
    this.arch = '',
    this.uptimeText = '',
    this.cpuModel = '',
    this.cpuCores = 0,
    this.cpuPct = 0.0,
    this.load1m = 0.0,
    this.load5m = 0.0,
    this.load15m = 0.0,
    this.memUsedMb = 0.0,
    this.memTotalMb = 0.0,
    this.swapUsedMb = 0.0,
    this.swapTotalMb = 0.0,
    this.diskUsedGb = 0.0,
    this.diskTotalGb = 0.0,
    this.diskPct = 0.0,
    this.gpus = const <GpuMetric>[],
    this.slurmNodes = const <SlurmNode>[],
    this.topProcesses = const <TopProcess>[],
    this.sunshineRunning = false,
    this.sunshinePort = 47989,
  });

  final String osName;
  final String kernel;
  final String arch;
  final String uptimeText;
  final String cpuModel;
  final int cpuCores;
  final double cpuPct;
  final double load1m;
  final double load5m;
  final double load15m;
  final double memUsedMb;
  final double memTotalMb;
  final double swapUsedMb;
  final double swapTotalMb;
  final double diskUsedGb;
  final double diskTotalGb;
  final double diskPct;
  final List<GpuMetric> gpus;
  final List<SlurmNode> slurmNodes;
  final List<TopProcess> topProcesses;
  final bool sunshineRunning;
  final int sunshinePort;

  double get cpuFraction => (cpuPct / 100.0).clamp(0.0, 1.0);
  double get memFraction => memTotalMb > 0 ? (memUsedMb / memTotalMb).clamp(0.0, 1.0) : 0.0;
  double get swapFraction => swapTotalMb > 0 ? (swapUsedMb / swapTotalMb).clamp(0.0, 1.0) : 0.0;
  double get diskFraction =>
      diskPct > 0 ? (diskPct / 100.0).clamp(0.0, 1.0) : (diskTotalGb > 0 ? (diskUsedGb / diskTotalGb).clamp(0.0, 1.0) : 0.0);
  double get loadFraction => cpuCores > 0 ? (load1m / cpuCores).clamp(0.0, 1.0) : 0.0;

  factory HostMetrics.fromJson(Map<String, dynamic> json) {
    return HostMetrics(
      osName: _asString(json['os_name']),
      kernel: _asString(json['kernel']),
      arch: _asString(json['arch']),
      uptimeText: _asString(json['uptime_text']),
      cpuModel: _asString(json['cpu_model']),
      cpuCores: _asInt(json['cpu_cores']),
      cpuPct: _asDouble(json['cpu_pct']),
      load1m: _asDouble(json['load_1m']),
      load5m: _asDouble(json['load_5m']),
      load15m: _asDouble(json['load_15m']),
      memUsedMb: _asDouble(json['mem_used_mb']),
      memTotalMb: _asDouble(json['mem_total_mb']),
      swapUsedMb: _asDouble(json['swap_used_mb']),
      swapTotalMb: _asDouble(json['swap_total_mb']),
      diskUsedGb: _asDouble(json['disk_used_gb']),
      diskTotalGb: _asDouble(json['disk_total_gb']),
      diskPct: _asDouble(json['disk_pct']),
      gpus: _asModelList(json['gpus'], GpuMetric.fromJson),
      slurmNodes: _asModelList(json['slurm_nodes'], SlurmNode.fromJson),
      topProcesses: _asModelList(json['top_processes'], TopProcess.fromJson),
      sunshineRunning: _asBool(json['sunshine_running']),
      sunshinePort: _asInt(json['sunshine_port'], 47989),
    );
  }
}

@immutable
class HostProbe {
  const HostProbe({
    required this.hostId,
    this.online = false,
    this.isCurrentDevice = false,
    this.sshReachable = false,
    this.meshReachable = false,
    this.pingReachable = false,
    this.fileAgentReachable = false,
    this.agentVersion = '',
    this.remoteUpdateSupported = false,
    this.activeAddress = '',
    this.routeBadge = '',
    this.isP2p = false,
    this.latencyMs,
    this.sunshineReachable = false,
    this.sunshineBusy = false,
    this.sunshinePaired = false,
    this.metrics,
    this.lastCheckedEpoch = 0,
    this.lastError = '',
  });

  final String hostId;
  final bool online;
  final bool isCurrentDevice;
  final bool sshReachable;
  final bool meshReachable;
  final bool pingReachable;
  final bool fileAgentReachable;
  final String agentVersion;
  final bool remoteUpdateSupported;
  final String activeAddress;
  final String routeBadge;
  final bool isP2p;
  final double? latencyMs;
  final bool sunshineReachable;
  final bool sunshineBusy;
  final bool sunshinePaired;
  final HostMetrics? metrics;
  final int lastCheckedEpoch;
  final String lastError;

  bool get isLegacyAgent =>
      agentVersion == '<4.0.17' || agentVersion.toLowerCase() == 'legacy';

  String get displayAgentVersion => agentVersion.isEmpty
      ? ''
      : (isLegacyAgent ? '<v4.0.17' : 'v$agentVersion');

  bool isBehindVersion(String referenceVersion) =>
      online &&
      agentVersion.isNotEmpty &&
      isVersionOlderThan(agentVersion, referenceVersion);

  factory HostProbe.fromJson(Map<String, dynamic> json) {
    final metricsRaw = json['metrics'];
    return HostProbe(
      hostId: _asString(json['host_id']),
      online: _asBool(json['online']),
      isCurrentDevice: _asBool(json['is_current_device']),
      sshReachable: _asBool(json['ssh_reachable']),
      meshReachable: _asBool(json['mesh_reachable']),
      pingReachable: _asBool(json['ping_reachable']),
      fileAgentReachable: _asBool(json['file_agent_reachable']),
      agentVersion: _asString(json['agent_version']),
      remoteUpdateSupported: _asBool(json['remote_update_supported']),
      activeAddress: _asString(json['active_address']),
      routeBadge: _asString(json['route_badge']),
      isP2p: _asBool(json['is_p2p']),
      latencyMs: _asNullableDouble(json['latency_ms']),
      sunshineReachable: _asBool(json['sunshine_reachable']),
      sunshineBusy: _asBool(json['sunshine_busy']),
      sunshinePaired: _asBool(json['sunshine_paired']),
      metrics: metricsRaw is Map ? HostMetrics.fromJson(_asMap(metricsRaw)) : null,
      lastCheckedEpoch: _asInt(json['last_checked_epoch']),
      lastError: _asString(json['last_error']),
    );
  }
}

/// Computed capability matrix matching `02_core_nav.js::getHostCaps`.
@immutable
class HostCapabilities {
  const HostCapabilities({
    required this.isSelf,
    required this.platform,
    required this.platformLabel,
    required this.isMobile,
    required this.sshReachable,
    required this.fileAgentReachable,
    required this.supportsRemoteDesktop,
    required this.supportsSsh,
    required this.supportsPty,
    required this.supportsFileTransfer,
  });

  final bool isSelf;
  final String platform; // 'windows' | 'macos' | 'linux' | 'ios' | 'android' | 'unknown'
  final String platformLabel;
  final bool isMobile;
  final bool sshReachable;
  final bool fileAgentReachable;
  final bool supportsRemoteDesktop;
  final bool supportsSsh;
  final bool supportsPty;
  final bool supportsFileTransfer;

  static HostCapabilities resolve({
    required HostConfig host,
    HostProbe? probe,
    String localVirtualIp = '',
    String localHostPlatform = '',
    bool isMobileClient = false,
  }) {
    final myVip = localVirtualIp.trim().toLowerCase();
    final hVip = host.virtualIp.trim().toLowerCase();
    final hHost = host.hostname.trim().toLowerCase();
    final isSelf = (probe?.isCurrentDevice ?? false) ||
        (myVip.isNotEmpty && (hVip == myVip || hHost == myVip));

    final rawPlat = (host.platform.isNotEmpty
            ? host.platform
            : (probe?.metrics?.osName ?? ''))
        .toLowerCase();

    String parsePlatformString(String value) {
      if (value.contains('mac') || value.contains('darwin')) {
        return 'macos';
      } else if (value.contains('ios') || value.contains('ipad') || value.contains('iphone')) {
        return 'ios';
      } else if (value.contains('android')) {
        return 'android';
      } else if (value.contains('win')) {
        return 'windows';
      } else if (value.contains('linux') || value.contains('ubuntu') || value.contains('debian')) {
        return 'linux';
      }
      return 'unknown';
    }

    String platform = 'unknown';
    if (isSelf) {
      platform = parsePlatformString(localHostPlatform.toLowerCase());
      if (platform == 'unknown') {
        platform = parsePlatformString(rawPlat);
      }
    } else {
      platform = parsePlatformString(rawPlat);
    }

    final isMobile = platform == 'ios' || platform == 'android';
    // Only mark SSH reachable when the probe explicitly confirms OpenSSH is listening;
    // Windows PeerFS hosts populate `probe.metrics` over PeerFS without OpenSSH.
    final sshReachable = probe?.sshReachable ?? false;
    final fileAgentReachable = probe?.fileAgentReachable ?? false;
    final supportsRemoteDesktop = !isSelf && !isMobile;
    final supportsSsh =
        !isSelf && !isMobile && !isMobileClient && (platform != 'windows' || sshReachable);
    final supportsPty = !isMobile &&
        (isSelf ||
            host.isCloud ||
            host.isLan ||
            fileAgentReachable ||
            (probe?.meshReachable ?? false));
    final supportsFileTransfer = !isSelf &&
        !isMobile &&
        (supportsSsh || fileAgentReachable || host.isLan || (isMobileClient && host.isCloud));

    final platformLabel = switch (platform) {
      'windows' => 'Windows',
      'macos' => 'macOS',
      'linux' => 'Linux',
      'ios' => 'iOS / iPadOS',
      'android' => 'Android',
      _ => '',
    };

    return HostCapabilities(
      isSelf: isSelf,
      platform: platform,
      platformLabel: platformLabel,
      isMobile: isMobile,
      sshReachable: sshReachable,
      fileAgentReachable: fileAgentReachable,
      supportsRemoteDesktop: supportsRemoteDesktop,
      supportsSsh: supportsSsh,
      supportsPty: supportsPty,
      supportsFileTransfer: supportsFileTransfer,
    );
  }
}

@immutable
class PortForwardRule {
  const PortForwardRule({
    required this.id,
    required this.hostId,
    required this.name,
    this.direction = 'local',
    required this.localPort,
    this.remoteHost = '127.0.0.1',
    required this.remotePort,
  });

  final String id;
  final String hostId;
  final String name;
  final String direction; // 'local' | 'remote' | 'socks'
  final int localPort;
  final String remoteHost;
  final int remotePort;

  factory PortForwardRule.fromJson(Map<String, dynamic> json) {
    return PortForwardRule(
      id: _asString(json['id']),
      hostId: _asString(json['host_id']),
      name: _asString(json['name']),
      direction: _asString(json['direction'], 'local'),
      localPort: _asInt(json['local_port']),
      remoteHost: _asString(json['remote_host'], '127.0.0.1'),
      remotePort: _asInt(json['remote_port']),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'host_id': hostId,
        'name': name,
        'direction': direction,
        'local_port': localPort,
        'remote_host': remoteHost,
        'remote_port': remotePort,
      };
}

@immutable
class LocalHostState {
  const LocalHostState({
    this.available = false,
    this.binaryPath = '',
    this.running = false,
    this.confPath = '',
    this.encoder = 'auto',
    this.port = 47989,
    this.pairedClientsCount = 0,
    this.sshInstalled = false,
    this.sshRunning = false,
    this.meshRunning = false,
    this.fullReady = false,
    this.sshUser = '',
  });

  final bool available;
  final String binaryPath;
  final bool running;
  final String confPath;
  final String encoder;
  final int port;
  final int pairedClientsCount;
  final bool sshInstalled;
  final bool sshRunning;
  final bool meshRunning;
  final bool fullReady;
  final String sshUser;

  factory LocalHostState.fromJson(Map<String, dynamic> json) {
    return LocalHostState(
      available: _asBool(json['available']),
      binaryPath: _asString(json['binary_path']),
      running: _asBool(json['running']),
      confPath: _asString(json['conf_path']),
      encoder: _asString(json['encoder'], 'auto'),
      port: _asInt(json['port'], 47989),
      pairedClientsCount: _asInt(json['paired_clients_count']),
      sshInstalled: _asBool(json['ssh_installed']),
      sshRunning: _asBool(json['ssh_running']),
      meshRunning: _asBool(json['mesh_running']),
      fullReady: _asBool(json['full_ready']),
      sshUser: _asString(json['ssh_user']),
    );
  }
}

@immutable
class MeshPeer {
  const MeshPeer({
    this.ipv4 = '',
    this.hostname = '',
    this.isP2p = false,
    this.hopCount = 0,
    this.tunnelProto = '',
    this.relayVia = '',
    this.latencyMs,
    this.lossRatePct,
  });

  final String ipv4;
  final String hostname;
  final bool isP2p;
  final int hopCount;
  final String tunnelProto;
  final String relayVia;
  final double? latencyMs;
  final double? lossRatePct;

  String get routeBadge {
    final p = tunnelProto.toLowerCase();
    if (isP2p) {
      return p.contains('tcp') && !p.contains('udp') ? 'P2P TCP' : 'P2P';
    }
    if (p.contains('tcp')) return 'TCP Relay';
    return 'Relay';
  }

  factory MeshPeer.fromJson(Map<String, dynamic> json) {
    return MeshPeer(
      ipv4: _asString(json['ipv4']),
      hostname: _asString(json['hostname']),
      isP2p: _asBool(json['is_p2p']),
      hopCount: _asInt(json['hop_count']),
      tunnelProto: _asString(json['tunnel_proto']),
      relayVia: _asString(json['relay_via']),
      latencyMs: _asNullableDouble(json['latency_ms']),
      lossRatePct: _asNullableDouble(json['loss_rate_pct']),
    );
  }
}

@immutable
class AccountState {
  const AccountState({
    this.loggedIn = false,
    this.username = '',
    this.displayName = '',
    this.avatar = '',
    this.serverUrl = '',
    this.deviceName = '',
    this.virtualIp = '',
    this.virtualCidr = '',
    this.seedUri = '',
    this.routingMode = 'latency',
    this.daemonRunning = false,
    this.peers = const <MeshPeer>[],
  });

  final bool loggedIn;
  final String username;
  final String displayName;
  final String avatar;
  final String serverUrl;
  final String deviceName;
  final String virtualIp;
  final String virtualCidr;
  final String seedUri;
  final String routingMode; // 'latency' | 'quality'
  final bool daemonRunning;
  final List<MeshPeer> peers;

  String get effectiveName => displayName.isNotEmpty ? displayName : username;

  factory AccountState.fromJson(Map<String, dynamic> json) {
    return AccountState(
      loggedIn: _asBool(json['logged_in']),
      username: _asString(json['username']),
      displayName: _asString(json['display_name']),
      avatar: _asString(json['avatar']),
      serverUrl: _asString(json['server_url']),
      deviceName: _asString(json['device_name']),
      virtualIp: _asString(json['virtual_ip']),
      virtualCidr: _asString(json['virtual_cidr']),
      seedUri: _asString(json['seed_uri']),
      routingMode: _asString(json['routing_mode'], 'latency'),
      daemonRunning: _asBool(json['daemon_running']),
      peers: _asModelList(json['peers'], MeshPeer.fromJson),
    );
  }
}

@immutable
class AppSettings {
  const AppSettings({
    this.language = 'zh',
    this.meshRoutingMode = 'latency',
    this.theme = 'system',
    this.launchAtLogin = false,
    this.silentStart = false,
    this.autoStartHost = true,
    this.autoLockOnDisconnect = false,
    this.acceptedTermsVersion = '',
  });

  final String language; // 'zh' | 'en'
  final String meshRoutingMode; // 'latency' | 'quality'
  final String theme; // 'system' | 'light' | 'dark'
  final bool launchAtLogin;
  final bool silentStart;
  final bool autoStartHost;
  final bool autoLockOnDisconnect;
  final String acceptedTermsVersion;

  NdLocale get locale => NdLocale.fromCode(language);

  factory AppSettings.fromJson(Map<String, dynamic> json) {
    return AppSettings(
      language: _asString(json['language'], 'zh'),
      meshRoutingMode: _asString(json['mesh_routing_mode'], 'latency'),
      theme: _asString(json['theme'], 'system'),
      launchAtLogin: _asBool(json['launch_at_login']),
      silentStart: _asBool(json['silent_start']),
      autoStartHost: _asBool(json['auto_start_host'], true),
      autoLockOnDisconnect: _asBool(json['auto_lock_on_disconnect']),
      acceptedTermsVersion: _asString(json['accepted_terms_version']),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'language': language,
        'mesh_routing_mode': meshRoutingMode,
        'theme': theme,
        'launch_at_login': launchAtLogin,
        'silent_start': silentStart,
        'auto_start_host': autoStartHost,
        'auto_lock_on_disconnect': autoLockOnDisconnect,
        'accepted_terms_version': acceptedTermsVersion,
      };

  AppSettings copyWith({
    String? language,
    String? meshRoutingMode,
    String? theme,
    bool? launchAtLogin,
    bool? silentStart,
    bool? autoStartHost,
    bool? autoLockOnDisconnect,
    String? acceptedTermsVersion,
  }) {
    return AppSettings(
      language: language ?? this.language,
      meshRoutingMode: meshRoutingMode ?? this.meshRoutingMode,
      theme: theme ?? this.theme,
      launchAtLogin: launchAtLogin ?? this.launchAtLogin,
      silentStart: silentStart ?? this.silentStart,
      autoStartHost: autoStartHost ?? this.autoStartHost,
      autoLockOnDisconnect: autoLockOnDisconnect ?? this.autoLockOnDisconnect,
      acceptedTermsVersion: acceptedTermsVersion ?? this.acceptedTermsVersion,
    );
  }
}

@immutable
class StreamExitNotice {
  const StreamExitNotice({
    required this.id,
    required this.hostAlias,
    required this.code,
    required this.messageZh,
    required this.messageEn,
  });

  final int id;
  final String hostAlias;
  final int code;
  final String messageZh;
  final String messageEn;

  String localizedMessage(NdLocale locale) =>
      locale == NdLocale.en ? messageEn : messageZh;

  factory StreamExitNotice.fromJson(Map<String, dynamic> json) {
    return StreamExitNotice(
      id: _asInt(json['id']),
      hostAlias: _asString(json['host_alias']),
      code: _asInt(json['code']),
      messageZh: _asString(json['message_zh']),
      messageEn: _asString(json['message_en']),
    );
  }
}

@immutable
class UpdateInfo {
  const UpdateInfo({
    this.currentVersion = '',
    this.latestVersion = '',
    this.hasUpdate = false,
    this.state = 'idle',
    this.releaseTitle = '',
    this.releaseNotes = '',
    this.releaseUrl = '',
    this.assetName = '',
    this.downloadUrl = '',
    this.expectedSha256 = '',
    this.bytesReceived = 0,
    this.totalBytes = 0,
    this.message = '',
    this.downloadedPath = '',
    this.platform = '',
    this.privilegedUpdater = false,
  });

  final String currentVersion;
  final String latestVersion;
  final bool hasUpdate;
  final String state; // idle | checking | up_to_date | available | downloading | verifying | ready_to_install | installing | error
  final String releaseTitle;
  final String releaseNotes;
  final String releaseUrl;
  final String assetName;
  final String downloadUrl;
  final String expectedSha256;
  final int bytesReceived;
  final int totalBytes;
  final String message;
  final String downloadedPath;
  final String platform;
  final bool privilegedUpdater;

  double get downloadFraction =>
      totalBytes > 0 ? (bytesReceived / totalBytes).clamp(0.0, 1.0) : 0.0;

  int get downloadPercent => (downloadFraction * 100).round();

  bool get isReadyToInstall => state == 'ready_to_install' && downloadedPath.isNotEmpty;

  bool get isBusy =>
      state == 'checking' || state == 'downloading' || state == 'verifying' || state == 'installing';

  factory UpdateInfo.fromJson(Map<String, dynamic> json) {
    return UpdateInfo(
      currentVersion: _asString(json['current_version']),
      latestVersion: _asString(json['latest_version']),
      hasUpdate: _asBool(json['has_update']),
      state: _asString(json['state'], 'idle'),
      releaseTitle: _asString(json['release_title']),
      releaseNotes: _asString(json['release_notes']),
      releaseUrl: _asString(json['release_url']),
      assetName: _asString(json['asset_name']),
      downloadUrl: _asString(json['download_url']),
      expectedSha256: _asString(json['expected_sha256']),
      bytesReceived: _asInt(json['bytes_received']),
      totalBytes: _asInt(json['total_bytes']),
      message: _asString(json['message']),
      downloadedPath: _asString(json['downloaded_path']),
      platform: _asString(json['platform']),
      privilegedUpdater: _asBool(json['privileged_updater']),
    );
  }
}

@immutable
class EngineState {
  const EngineState({
    this.hostPlatform = '',
    this.hosts = const <HostConfig>[],
    this.probes = const <String, HostProbe>{},
    this.account = const AccountState(),
    this.localHost = const LocalHostState(),
    this.portForwards = const <PortForwardRule>[],
    this.activeForwardIds = const <String>[],
    this.settings = const AppSettings(),
    this.stateDir = '',
    this.clientUniqueId = '',
    this.lastStreamNotice,
    this.update = const UpdateInfo(),
    this.hasPendingDeeplink = false,
  });

  final String hostPlatform;
  final List<HostConfig> hosts;
  final Map<String, HostProbe> probes;
  final AccountState account;
  final LocalHostState localHost;
  final List<PortForwardRule> portForwards;
  final List<String> activeForwardIds;
  final AppSettings settings;
  final String stateDir;
  final String clientUniqueId;
  final StreamExitNotice? lastStreamNotice;
  final UpdateInfo update;
  final bool hasPendingDeeplink;

  /// Alias matching Rust `FullStatePayload.mesh`.
  AccountState get mesh => account;

  factory EngineState.fromJson(Map<String, dynamic> json) {
    final probesMap = <String, HostProbe>{};
    final rawProbes = json['probes'];
    if (rawProbes is Map) {
      rawProbes.forEach((key, value) {
        if (value is Map) {
          probesMap[key.toString()] = HostProbe.fromJson(_asMap(value));
        }
      });
    }

    final noticeRaw = json['last_stream_notice'];
    final meshRaw = json['mesh'] ?? json['account'];

    return EngineState(
      hostPlatform: _asString(json['host_platform']),
      hosts: _asModelList(json['hosts'], HostConfig.fromJson),
      probes: probesMap,
      account: meshRaw is Map ? AccountState.fromJson(_asMap(meshRaw)) : const AccountState(),
      localHost: json['local_host'] is Map
          ? LocalHostState.fromJson(_asMap(json['local_host']))
          : const LocalHostState(),
      portForwards: _asModelList(json['port_forwards'], PortForwardRule.fromJson),
      activeForwardIds: _asStringList(json['active_forward_ids']),
      settings: json['settings'] is Map
          ? AppSettings.fromJson(_asMap(json['settings']))
          : const AppSettings(),
      stateDir: _asString(json['state_dir']),
      clientUniqueId: _asString(json['client_unique_id']),
      lastStreamNotice: noticeRaw is Map ? StreamExitNotice.fromJson(_asMap(noticeRaw)) : null,
      update: json['update'] is Map
          ? UpdateInfo.fromJson(_asMap(json['update']))
          : const UpdateInfo(),
      hasPendingDeeplink: _asBool(json['has_pending_deeplink']),
    );
  }
}

// ---------------------------------------------------------------------------
// Display Privacy, Permissions & Access Password Models
// ---------------------------------------------------------------------------

@immutable
class HostDisplayInfo {
  const HostDisplayInfo({
    this.id = '',
    this.name = '',
    this.width = 0,
    this.height = 0,
    this.isVirtual = false,
    this.isPrimary = false,
    this.isBuiltin = false,
    this.supportsBacklight = false,
  });

  final String id;
  final String name;
  final int width;
  final int height;
  final bool isVirtual;
  final bool isPrimary;
  final bool isBuiltin;
  final bool supportsBacklight;

  factory HostDisplayInfo.fromJson(Map<String, dynamic> json) {
    return HostDisplayInfo(
      id: _asString(json['id']),
      name: _asString(json['name']),
      width: _asInt(json['width']),
      height: _asInt(json['height']),
      isVirtual: _asBool(json['is_virtual']),
      isPrimary: _asBool(json['is_primary']),
      isBuiltin: _asBool(json['is_builtin']),
      supportsBacklight: _asBool(json['supports_backlight']),
    );
  }
}

@immutable
class DisplayPrivacyStatus {
  const DisplayPrivacyStatus({
    this.ok = true,
    this.os = '',
    this.privacyActive = false,
    this.privacyMethod = '',
    this.virtualDisplayActive = false,
    this.virtualDisplaySupported = false,
    this.virtualDisplayId = '',
    this.virtualDisplayName = '',
    this.virtualDisplayMode = '',
    this.virtualDisplayPlacement = 'right',
    this.virtualDisplayWidth = 0,
    this.virtualDisplayHeight = 0,
    this.virtualDisplayFps = 60,
    this.virtualDisplayHidpi = false,
    this.virtualDisplayBackend = '',
    this.activeDisplayId = '',
    this.displays = const <HostDisplayInfo>[],
    this.message = '',
  });

  final bool ok;
  final String os;
  final bool privacyActive;
  final String privacyMethod;
  final bool virtualDisplayActive;
  final bool virtualDisplaySupported;
  final String virtualDisplayId;
  final String virtualDisplayName;
  final String virtualDisplayMode;
  final String virtualDisplayPlacement;
  final int virtualDisplayWidth;
  final int virtualDisplayHeight;
  final int virtualDisplayFps;
  final bool virtualDisplayHidpi;
  final String virtualDisplayBackend;
  final String activeDisplayId;
  final List<HostDisplayInfo> displays;
  final String message;

  factory DisplayPrivacyStatus.fromJson(Map<String, dynamic> json) {
    final target = json['status'] is Map ? _asMap(json['status']) : json;
    return DisplayPrivacyStatus(
      ok: _asBool(target['ok'], true),
      os: _asString(target['os']),
      privacyActive: _asBool(target['privacy_active']),
      privacyMethod: _asString(target['privacy_method']),
      virtualDisplayActive: _asBool(target['virtual_display_active'] ?? target['active']),
      virtualDisplaySupported: _asBool(target['virtual_display_supported']),
      virtualDisplayId: _asString(target['virtual_display_id']),
      virtualDisplayName: _asString(target['virtual_display_name']),
      virtualDisplayMode: _asString(target['virtual_display_mode'] ?? target['mode']),
      virtualDisplayPlacement: _asString(target['virtual_display_placement'], 'right'),
      virtualDisplayWidth: _asInt(target['virtual_display_width'] ?? target['width']),
      virtualDisplayHeight: _asInt(target['virtual_display_height'] ?? target['height']),
      virtualDisplayFps: _asInt(target['virtual_display_fps'] ?? target['fps'], 60),
      virtualDisplayHidpi: _asBool(target['virtual_display_hidpi']),
      virtualDisplayBackend: _asString(target['virtual_display_backend']),
      activeDisplayId: _asString(target['active_display_id']),
      displays: _asModelList(target['displays'], HostDisplayInfo.fromJson),
      message: _asString(target['message']),
    );
  }
}

@immutable
class LocalHostPermissions {
  const LocalHostPermissions({
    this.platform = '',
    this.screenRecording = false,
    this.accessibility = false,
    this.inputMonitoring = false,
    this.fullDiskAccess = false,
    this.firewallAllowed = false,
    this.sshRemoteLogin,
    this.virtualDisplaySupported = false,
    this.allGranted = false,
    this.message = '',
    this.lastLogHint = '',
  });

  final String platform;
  final bool screenRecording;
  final bool accessibility;
  final bool inputMonitoring;
  final bool fullDiskAccess;
  final bool firewallAllowed;
  final bool? sshRemoteLogin;
  final bool virtualDisplaySupported;
  final bool allGranted;
  final String message;
  final String lastLogHint;

  factory LocalHostPermissions.fromJson(Map<String, dynamic> json) {
    final src = json['permissions'] is Map ? _asMap(json['permissions']) : json;
    final sr = _asBool(src['screen_recording'], false);
    final acc = _asBool(src['accessibility'], false);
    final inp = _asBool(src['input_monitoring'], false);
    final fda = _asBool(src['full_disk_access'], false);
    final fw = _asBool(src['firewall_allowed'], false);
    final hasSsh = src.containsKey('ssh_remote_login') && src['ssh_remote_login'] != null;
    return LocalHostPermissions(
      platform: _asString(src['platform']),
      screenRecording: sr,
      accessibility: acc,
      inputMonitoring: inp,
      fullDiskAccess: fda,
      firewallAllowed: fw,
      sshRemoteLogin: hasSsh ? _asBool(src['ssh_remote_login']) : null,
      virtualDisplaySupported: _asBool(src['virtual_display_supported']),
      allGranted: _asBool(src['all_granted'], sr && acc && inp),
      message: _asString(src['message']),
      lastLogHint: _asString(src['last_log_hint']),
    );
  }
}

@immutable
class AuthorizedClientInfo {
  const AuthorizedClientInfo({
    required this.clientId,
    required this.deviceName,
    this.authorizedAt = 0,
  });

  final String clientId;
  final String deviceName;
  final int authorizedAt;

  factory AuthorizedClientInfo.fromJson(Map<String, dynamic> json) {
    return AuthorizedClientInfo(
      clientId: _asString(json['client_id']),
      deviceName: _asString(json['device_name']),
      authorizedAt: _asInt(json['authorized_at']),
    );
  }
}

@immutable
class AccessPasswordState {
  const AccessPasswordState({
    this.password = '',
    this.requireSameAccountPassword = false,
    this.authorizedCount = 0,
    this.authorizedClients = const <AuthorizedClientInfo>[],
  });

  final String password;
  final bool requireSameAccountPassword;
  final int authorizedCount;
  final List<AuthorizedClientInfo> authorizedClients;

  factory AccessPasswordState.fromJson(Map<String, dynamic> json) {
    final clients = _asModelList(json['authorized_clients'], AuthorizedClientInfo.fromJson);
    return AccessPasswordState(
      password: _asString(json['password']),
      requireSameAccountPassword: _asBool(json['require_same_account_password']),
      authorizedCount: _asInt(json['authorized_count'], clients.length),
      authorizedClients: clients,
    );
  }
}

// ---------------------------------------------------------------------------
// File Transfer, VS Code & Mount Models
// ---------------------------------------------------------------------------

@immutable
class FsEntry {
  const FsEntry({
    required this.name,
    required this.path,
    this.isDir = false,
    this.size = 0,
    this.modified = 0,
  });

  final String name;
  final String path;
  final bool isDir;
  final int size;
  final int modified;

  factory FsEntry.fromJson(Map<String, dynamic> json) {
    return FsEntry(
      name: _asString(json['name']),
      path: _asString(json['path']),
      isDir: _asBool(json['is_dir']),
      size: _asInt(json['size']),
      modified: _asInt(json['modified']),
    );
  }
}

@immutable
class FsListResult {
  const FsListResult({
    required this.cwd,
    this.home = '',
    this.transport = '',
    this.promptRemember = false,
    this.entries = const <FsEntry>[],
  });

  final String cwd;
  final String home;
  final String transport;
  final bool promptRemember;
  final List<FsEntry> entries;

  factory FsListResult.fromJson(Map<String, dynamic> json) {
    return FsListResult(
      cwd: _asString(json['cwd']),
      home: _asString(json['home']),
      transport: _asString(json['transport']),
      promptRemember: _asBool(json['prompt_remember']),
      entries: _asModelList(json['entries'], FsEntry.fromJson),
    );
  }
}

@immutable
class TransferTask {
  const TransferTask({
    required this.id,
    required this.hostId,
    required this.name,
    this.isDir = false,
    this.direction = 'upload',
    this.localPath = '',
    this.remotePath = '',
    this.conflictPolicy = 'overwrite',
    this.transport = '',
    this.bytesTransferred = 0,
    this.totalBytes = 0,
    this.speedBps = 0.0,
    this.status = 'queued',
    this.error = '',
  });

  final String id;
  final String hostId;
  final String name;
  final bool isDir;
  final String direction; // 'upload' | 'download'
  final String localPath;
  final String remotePath;
  final String conflictPolicy;
  final String transport;
  final int bytesTransferred;
  final int totalBytes;
  final double speedBps;
  final String status; // queued | transferring | completed | skipped | cancelled | failed
  final String error;

  bool get isActive => status == 'queued' || status == 'transferring';
  bool get isFinished => !isActive;

  double get progressFraction {
    if (status == 'completed') return 1.0;
    if (totalBytes <= 0) return 0.0;
    return (bytesTransferred / totalBytes).clamp(0.0, 1.0);
  }

  factory TransferTask.fromJson(Map<String, dynamic> json) {
    return TransferTask(
      id: _asString(json['id']),
      hostId: _asString(json['host_id']),
      name: _asString(json['name']),
      isDir: _asBool(json['is_dir']),
      direction: _asString(json['direction'], 'upload'),
      localPath: _asString(json['local_path']),
      remotePath: _asString(json['remote_path']),
      conflictPolicy: _asString(json['conflict_policy'], 'overwrite'),
      transport: _asString(json['transport']),
      bytesTransferred: _asInt(json['bytes_transferred']),
      totalBytes: _asInt(json['total_bytes']),
      speedBps: _asDouble(json['speed_bps']),
      status: _asString(json['status'], 'queued'),
      error: _asString(json['error']),
    );
  }
}

@immutable
class VsCodeWorkspace {
  const VsCodeWorkspace({
    required this.hostAlias,
    required this.remotePath,
    this.displayName = '',
    this.kind = 'folder',
    this.isOpen = false,
    this.isLastActive = false,
    this.lastOpenedEpoch = 0,
  });

  final String hostAlias;
  final String remotePath;
  final String displayName;
  final String kind; // 'folder' | 'workspace'
  final bool isOpen;
  final bool isLastActive;
  final int lastOpenedEpoch;

  String get title {
    if (displayName.isNotEmpty) return displayName;
    final trimmed = remotePath.replaceAll(RegExp(r'/+$'), '');
    final idx = trimmed.lastIndexOf('/');
    return idx >= 0 ? trimmed.substring(idx + 1) : trimmed;
  }

  factory VsCodeWorkspace.fromJson(Map<String, dynamic> json) {
    final rawAlias = _asString(json['host_alias']);
    return VsCodeWorkspace(
      hostAlias: rawAlias.isNotEmpty ? rawAlias : _asString(json['authority_host']),
      remotePath: _asString(json['remote_path']),
      displayName: _asString(json['display_name']),
      kind: _asString(json['kind'], 'folder'),
      isOpen: _asBool(json['is_open'] ?? json['is_open_in_window']),
      isLastActive: _asBool(json['is_last_active']),
      lastOpenedEpoch: _asInt(json['last_opened_epoch'] ?? json['last_opened_at']),
    );
  }
}

@immutable
class MountRule {
  const MountRule({
    required this.id,
    required this.hostId,
    this.hostAlias = '',
    required this.name,
    required this.remotePath,
    required this.localPath,
    this.strategy = 'smbFirst',
    this.mounted = false,
    this.autoMount = false,
    this.readOnly = false,
    this.error = '',
  });

  final String id;
  final String hostId;
  final String hostAlias;
  final String name;
  final String remotePath;
  final String localPath;
  final String strategy;
  final bool mounted;
  final bool autoMount;
  final bool readOnly;
  final String error;

  factory MountRule.fromJson(Map<String, dynamic> json) {
    final rawStrategy = _asString(json['strategy'], 'smbFirst').trim();
    return MountRule(
      id: _asString(json['id']),
      hostId: _asString(json['host_id'] ?? json['hostId']),
      hostAlias: _asString(json['host_alias'] ?? json['hostAlias']),
      name: _asString(json['name'] ?? json['label']),
      remotePath: _asString(json['remote_path'] ?? json['remotePath']),
      localPath: _asString(json['local_path'] ?? json['localPath']),
      strategy: rawStrategy.isEmpty ? 'smbFirst' : rawStrategy,
      mounted: _asBool(json['mounted']),
      autoMount: _asBool(json['auto_mount'] ?? json['autoMount']),
      readOnly: _asBool(json['read_only'] ?? json['readOnly']),
      error: _asString(json['error']),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'host_id': hostId,
        'host_alias': hostAlias,
        'name': name,
        'remote_path': remotePath,
        'local_path': localPath,
        'strategy': strategy,
        'auto_mount': autoMount,
        'read_only': readOnly,
      };
}

// ---------------------------------------------------------------------------
// Co-op Rooms, Remote Collaboration & Voice Models
// ---------------------------------------------------------------------------

@immutable
class CoopExposedPort {
  const CoopExposedPort({
    required this.port,
    this.protocol = 'tcp',
    this.label = '',
    this.connectAddress = '',
  });

  final int port;
  final String protocol;
  final String label;
  final String connectAddress;

  factory CoopExposedPort.fromJson(Map<String, dynamic> json) {
    return CoopExposedPort(
      port: _asInt(json['port']),
      protocol: _asString(json['protocol'], 'tcp'),
      label: _asString(json['label']),
      connectAddress: _asString(json['connect_address']),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'port': port,
        'protocol': protocol,
        'label': label,
        'connect_address': connectAddress,
      };
}

@immutable
class RoomHostInfo {
  const RoomHostInfo({
    this.userId = 0,
    this.username = '',
    this.displayName = '',
    this.avatar = '',
    this.deviceId = '',
    this.deviceName = '',
    this.platform = '',
    this.virtualIp = '',
    this.online = false,
    this.active = false,
  });

  final int userId;
  final String username;
  final String displayName;
  final String avatar;
  final String deviceId;
  final String deviceName;
  final String platform;
  final String virtualIp;
  final bool online;
  final bool active;

  String get effectiveName => displayName.isNotEmpty ? displayName : username;

  factory RoomHostInfo.fromJson(Map<String, dynamic> json) {
    return RoomHostInfo(
      userId: _asInt(json['user_id']),
      username: _asString(json['username']),
      displayName: _asString(json['display_name']),
      avatar: _asString(json['avatar']),
      deviceId: _asString(json['device_id']),
      deviceName: _asString(json['device_name']),
      platform: _asString(json['platform']),
      virtualIp: _asString(json['virtual_ip']),
      online: _asBool(json['online']),
      active: _asBool(json['active']),
    );
  }
}

@immutable
class RoomMeshInfo {
  const RoomMeshInfo({
    this.networkName = '',
    this.networkSecret = '',
    this.subnet = '',
    this.seedUri = '',
    this.listenPort = 28443,
  });

  final String networkName;
  final String networkSecret;
  final String subnet;
  final String seedUri;
  final int listenPort;

  factory RoomMeshInfo.fromJson(Map<String, dynamic> json) {
    return RoomMeshInfo(
      networkName: _asString(json['network_name']),
      networkSecret: _asString(json['network_secret']),
      subnet: _asString(json['subnet']),
      seedUri: _asString(json['seed_uri']),
      listenPort: _asInt(json['listen_port'], 28443),
    );
  }
}

@immutable
class CollabPeerCert {
  const CollabPeerCert({
    this.username = '',
    this.deviceId = '',
    this.deviceName = '',
    this.platform = '',
    this.virtualIp = '',
    this.uniqueId = '',
    this.certPem = '',
    this.isGuest = false,
  });

  final String username;
  final String deviceId;
  final String deviceName;
  final String platform;
  final String virtualIp;
  final String uniqueId;
  final String certPem;
  final bool isGuest;

  factory CollabPeerCert.fromJson(Map<String, dynamic> json) {
    return CollabPeerCert(
      username: _asString(json['username']),
      deviceId: _asString(json['device_id']),
      deviceName: _asString(json['device_name']),
      platform: _asString(json['platform']),
      virtualIp: _asString(json['virtual_ip']),
      uniqueId: _asString(json['unique_id']),
      certPem: _asString(json['cert_pem']),
      isGuest: _asBool(json['is_guest']),
    );
  }
}

@immutable
class CoopMember {
  const CoopMember({
    this.userId = 0,
    this.guestId = 0,
    this.isGuest = false,
    this.username = '',
    this.displayName = '',
    this.avatar = '',
    this.deviceId = '',
    this.deviceName = '',
    this.platform = '',
    this.virtualIp = '',
    this.role = 'member',
    this.isOwner = false,
    this.isSelf = false,
    this.active = false,
    this.online = false,
    this.lastSeen = 0,
  });

  final int userId;
  final int guestId;
  final bool isGuest;
  final String username;
  final String displayName;
  final String avatar;
  final String deviceId;
  final String deviceName;
  final String platform;
  final String virtualIp;
  final String role;
  final bool isOwner;
  final bool isSelf;
  final bool active;
  final bool online;
  final int lastSeen;

  String get effectiveName => displayName.isNotEmpty ? displayName : username;

  factory CoopMember.fromJson(Map<String, dynamic> json) {
    return CoopMember(
      userId: _asInt(json['user_id']),
      guestId: _asInt(json['guest_id']),
      isGuest: _asBool(json['is_guest']),
      username: _asString(json['username']),
      displayName: _asString(json['display_name']),
      avatar: _asString(json['avatar']),
      deviceId: _asString(json['device_id']),
      deviceName: _asString(json['device_name']),
      platform: _asString(json['platform']),
      virtualIp: _asString(json['virtual_ip']),
      role: _asString(json['role'], 'member'),
      isOwner: _asBool(json['is_owner']),
      isSelf: _asBool(json['is_self']),
      active: _asBool(json['active']),
      online: _asBool(json['online']),
      lastSeen: _asInt(json['last_seen']),
    );
  }
}

@immutable
class CoopRoom {
  const CoopRoom({
    required this.id,
    this.roomType = 'game',
    this.status = 'active',
    this.expiresAt = 0,
    this.roomCode = '',
    this.inviteCode = '',
    this.shareUrl = '',
    this.shareText = '',
    this.name = '',
    this.gameName = '',
    this.hasPassword = false,
    this.ownerUserId = 0,
    this.ownerUsername = '',
    this.isOwner = false,
    this.isHost = false,
    this.isGuestViewer = false,
    this.myRole = '',
    this.myVirtualIp = '',
    this.myVirtualCidr = '',
    this.isActiveOnThisDevice = false,
    this.aclRevision = 0,
    this.maxMembers = 8,
    this.hostSunshineHttpPort = 47989,
    this.collabPeer,
    this.host,
    this.exposedPorts = const <CoopExposedPort>[],
    this.mesh = const RoomMeshInfo(),
    this.members = const <CoopMember>[],
    this.createdAt = 0,
    this.updatedAt = 0,
  });

  final String id;
  final String roomType; // 'game' | 'collab'
  final String status;
  final int expiresAt;
  final String roomCode;
  final String inviteCode;
  final String shareUrl;
  final String shareText;
  final String name;
  final String gameName;
  final bool hasPassword;
  final int ownerUserId;
  final String ownerUsername;
  final bool isOwner;
  final bool isHost;
  final bool isGuestViewer;
  final String myRole;
  final String myVirtualIp;
  final String myVirtualCidr;
  final bool isActiveOnThisDevice;
  final int aclRevision;
  final int maxMembers;
  final int hostSunshineHttpPort;
  final CollabPeerCert? collabPeer;
  final RoomHostInfo? host;
  final List<CoopExposedPort> exposedPorts;
  final RoomMeshInfo mesh;
  final List<CoopMember> members;
  final int createdAt;
  final int updatedAt;

  bool get isCollab => roomType.toLowerCase() == 'collab';
  bool get isGame => !isCollab;

  factory CoopRoom.fromJson(Map<String, dynamic> json) {
    return CoopRoom(
      id: _asString(json['id']),
      roomType: _asString(json['room_type'], 'game'),
      status: _asString(json['status'], 'active'),
      expiresAt: _asInt(json['expires_at']),
      roomCode: _asString(json['room_code']),
      inviteCode: _asString(json['invite_code']),
      shareUrl: _asString(json['share_url']),
      shareText: _asString(json['share_text']),
      name: _asString(json['name']),
      gameName: _asString(json['game_name']),
      hasPassword: _asBool(json['has_password']),
      ownerUserId: _asInt(json['owner_user_id']),
      ownerUsername: _asString(json['owner_username']),
      isOwner: _asBool(json['is_owner']),
      isHost: _asBool(json['is_host']),
      isGuestViewer: _asBool(json['is_guest_viewer']),
      myRole: _asString(json['my_role']),
      myVirtualIp: _asString(json['my_virtual_ip']),
      myVirtualCidr: _asString(json['my_virtual_cidr']),
      isActiveOnThisDevice: _asBool(json['is_active_on_this_device']),
      aclRevision: _asInt(json['acl_revision']),
      maxMembers: _asInt(json['max_members'], 8),
      hostSunshineHttpPort: _asInt(json['host_sunshine_http_port'], 47989),
      collabPeer: json['collab_peer'] is Map
          ? CollabPeerCert.fromJson(_asMap(json['collab_peer']))
          : null,
      host: json['host'] is Map ? RoomHostInfo.fromJson(_asMap(json['host'])) : null,
      exposedPorts: _asModelList(json['exposed_ports'], CoopExposedPort.fromJson),
      mesh: json['mesh'] is Map ? RoomMeshInfo.fromJson(_asMap(json['mesh'])) : const RoomMeshInfo(),
      members: _asModelList(json['members'], CoopMember.fromJson),
      createdAt: _asInt(json['created_at']),
      updatedAt: _asInt(json['updated_at']),
    );
  }
}

@immutable
class CoopRoomsPayload {
  const CoopRoomsPayload({
    this.loggedIn = false,
    this.rooms = const <CoopRoom>[],
    this.guestRoom,
    this.roomPeers = const <MeshPeer>[],
  });

  final bool loggedIn;
  final List<CoopRoom> rooms;
  final CoopRoom? guestRoom;
  final List<MeshPeer> roomPeers;

  List<CoopRoom> get gameRooms =>
      rooms.where((r) => r.isGame).toList(growable: false);

  CoopRoom? get activeGameRoom {
    if (guestRoom != null && guestRoom!.isGame) return guestRoom;
    for (final r in rooms) {
      if (r.isGame && r.isActiveOnThisDevice) return r;
    }
    return null;
  }

  CoopRoom? get activeCollabRoom {
    if (guestRoom != null && guestRoom!.isCollab) return guestRoom;
    for (final r in rooms) {
      if (r.isCollab && r.isActiveOnThisDevice) return r;
    }
    for (final r in rooms) {
      if (r.isCollab) return r;
    }
    return null;
  }

  factory CoopRoomsPayload.fromJson(Map<String, dynamic> json) {
    return CoopRoomsPayload(
      loggedIn: _asBool(json['logged_in']),
      rooms: _asModelList(json['rooms'], CoopRoom.fromJson),
      guestRoom: json['guest_room'] is Map ? CoopRoom.fromJson(_asMap(json['guest_room'])) : null,
      roomPeers: _asModelList(json['room_peers'], MeshPeer.fromJson),
    );
  }
}

@immutable
class CollabSession {
  const CollabSession({
    this.inviteCode = '',
    this.shareUrl = '',
    this.shareText = '',
    this.serverUrl = '',
    this.guestToken = '',
    this.room,
  });

  final String inviteCode;
  final String shareUrl;
  final String shareText;
  final String serverUrl;
  final String guestToken;
  final CoopRoom? room;

  factory CollabSession.fromJson(Map<String, dynamic> json) {
    final roomRaw = json['room'];
    final room = roomRaw is Map ? CoopRoom.fromJson(_asMap(roomRaw)) : null;
    return CollabSession(
      inviteCode: _asString(json['invite_code'], room?.inviteCode ?? ''),
      shareUrl: _asString(json['share_url'], room?.shareUrl ?? ''),
      shareText: _asString(json['share_text'], room?.shareText ?? ''),
      serverUrl: _asString(json['server_url']),
      guestToken: _asString(json['guest_token']),
      room: room,
    );
  }
}

@immutable
class ParsedInviteLink {
  const ParsedInviteLink({
    this.kind = 'collab',
    this.code = '',
    this.inviter = '',
    this.serverUrl = '',
  });

  final String kind; // 'collab' | 'room'
  final String code;
  final String inviter;
  final String serverUrl;

  factory ParsedInviteLink.fromJson(Map<String, dynamic> json) {
    return ParsedInviteLink(
      kind: _asString(json['kind'], 'collab'),
      code: _asString(json['code']),
      inviter: _asString(json['inviter']),
      serverUrl: _asString(json['server_url']),
    );
  }
}

@immutable
class CollabInspectResult {
  const CollabInspectResult({
    this.roomType = 'collab',
    this.inviteCode = '',
    this.inviterUsername = '',
    this.roomName = '',
    this.hostDeviceName = '',
    this.hostPlatform = '',
    this.hasPassword = false,
    this.status = '',
    this.expiresAt = 0,
    this.shareUrl = '',
    this.shareText = '',
    this.serverUrl = '',
    this.parsed,
  });

  final String roomType;
  final String inviteCode;
  final String inviterUsername;
  final String roomName;
  final String hostDeviceName;
  final String hostPlatform;
  final bool hasPassword;
  final String status;
  final int expiresAt;
  final String shareUrl;
  final String shareText;
  final String serverUrl;
  final ParsedInviteLink? parsed;

  factory CollabInspectResult.fromJson(Map<String, dynamic> json) {
    final info = json['info'] is Map ? _asMap(json['info']) : json;
    final parsedRaw = json['parsed'];
    return CollabInspectResult(
      roomType: _asString(info['room_type'], 'collab'),
      inviteCode: _asString(info['invite_code']),
      inviterUsername: _asString(info['inviter_username']),
      roomName: _asString(info['room_name']),
      hostDeviceName: _asString(info['host_device_name']),
      hostPlatform: _asString(info['host_platform']),
      hasPassword: _asBool(info['has_password']),
      status: _asString(info['status']),
      expiresAt: _asInt(info['expires_at']),
      shareUrl: _asString(info['share_url']),
      shareText: _asString(info['share_text']),
      serverUrl: _asString(json['server_url']),
      parsed: parsedRaw is Map ? ParsedInviteLink.fromJson(_asMap(parsedRaw)) : null,
    );
  }
}

@immutable
class VoiceState {
  const VoiceState({
    this.active = false,
    this.speakingIps = const <String>[],
    this.peerLevels = const <String, int>{},
    this.muted = false,
    this.selfSpeaking = false,
    this.selfLevel = 0,
    this.micError = '',
  });

  final bool active;
  final List<String> speakingIps;
  final Map<String, int> peerLevels;
  final bool muted;
  final bool selfSpeaking;
  final int selfLevel;
  final String micError;

  bool isSpeaking(String ip) => speakingIps.contains(ip);
  double levelFor(String ip) => ((peerLevels[ip] ?? 0) / 255.0).clamp(0.0, 1.0);

  factory VoiceState.fromJson(Map<String, dynamic> json) {
    final src = json['voice'] is Map ? _asMap(json['voice']) : json;
    final levels = <String, int>{};
    final rawLevels = src['peer_levels'];
    if (rawLevels is Map) {
      rawLevels.forEach((k, v) {
        levels[k.toString()] = _asInt(v);
      });
    }
    return VoiceState(
      active: _asBool(src['active']),
      speakingIps: _asStringList(src['speaking_ips']),
      peerLevels: levels,
      muted: _asBool(src['muted']),
      selfSpeaking: _asBool(src['self_speaking']),
      selfLevel: _asInt(src['self_level']),
      micError: _asString(src['mic_error']),
    );
  }
}

// ---------------------------------------------------------------------------
// Stream, Encoder & Engine Event Models
// ---------------------------------------------------------------------------

@immutable
class StreamLaunchResult {
  const StreamLaunchResult({
    required this.ok,
    this.message = '',
    this.promptRemember = false,
    this.code = '',
    this.error = '',
  });

  final bool ok;
  final String message;
  final bool promptRemember;
  final String code;
  final String error;

  factory StreamLaunchResult.fromJson(Map<String, dynamic> json) {
    return StreamLaunchResult(
      ok: _asBool(json['ok'], true),
      message: _asString(json['message']),
      promptRemember: _asBool(json['prompt_remember']),
      code: _asString(json['code']),
      error: _asString(json['error']),
    );
  }
}

@immutable
class RemoteEncoderStatus {
  const RemoteEncoderStatus({
    this.confPath = '',
    this.encoder = 'auto',
    this.capture = '',
    this.adapterName = '',
    this.port = 47989,
    this.sessionType = '',
    this.activeEncoder = '',
    this.encoderWarning = '',
    this.renderNodes = const <String>[],
    this.virtualMode = false,
    this.display = '',
  });

  final String confPath;
  final String encoder;
  final String capture;
  final String adapterName;
  final int port;
  final String sessionType;
  final String activeEncoder;
  final String encoderWarning;
  final List<String> renderNodes;
  final bool virtualMode;
  final String display;

  factory RemoteEncoderStatus.fromJson(Map<String, dynamic> json) {
    final src = json['status'] is Map ? _asMap(json['status']) : json;
    return RemoteEncoderStatus(
      confPath: _asString(src['conf_path']),
      encoder: _asString(src['encoder'], 'auto'),
      capture: _asString(src['capture']),
      adapterName: _asString(src['adapter_name']),
      port: _asInt(src['port'], 47989),
      sessionType: _asString(src['session_type']),
      activeEncoder: _asString(src['active_encoder']),
      encoderWarning: _asString(src['encoder_warning']),
      renderNodes: _asStringList(src['render_nodes']),
      virtualMode: _asBool(src['virtual_mode']),
      display: _asString(src['display']),
    );
  }
}

@immutable
class EngineEvent {
  const EngineEvent({
    required this.type,
    this.data = const <String, dynamic>{},
    this.id,
    this.receivedAt,
  });

  final String type; // e.g. 'state', 'state_changed', 'transfer', 'rooms', 'lan_pair_request', 'poll_tick'
  final Map<String, dynamic> data;
  final String? id;
  final DateTime? receivedAt;
}

// ---------------------------------------------------------------------------
// Zero-Account LAN Auto-Discovery & 6-Digit Mutual Confirmation Pairing
// ---------------------------------------------------------------------------

String _formatSixDigitCode(String raw) {
  final digits = raw.replaceAll(RegExp(r'\s+'), '');
  if (digits.length == 6) {
    return '${digits[0]} ${digits[1]} ${digits[2]}   ${digits[3]} ${digits[4]} ${digits[5]}';
  }
  return digits.split('').join(' ');
}

String _formatOsLabel(String raw) {
  final low = raw.trim().toLowerCase();
  if (low.contains('mac') || low.contains('darwin')) return 'macOS';
  if (low.contains('win')) return 'Windows';
  if (low.contains('linux')) return 'Linux';
  return raw.trim();
}

@immutable
class LanPeer {
  const LanPeer({
    this.deviceId = '',
    this.deviceName = '',
    this.os = '',
    this.lanIp = '',
    this.peerFsPort = 48025,
    this.sunshinePort = 47989,
    this.version = '',
    this.lastSeenEpoch = 0,
  });

  final String deviceId;
  final String deviceName;
  final String os;
  final String lanIp;
  final int peerFsPort;
  final int sunshinePort;
  final String version;
  final int lastSeenEpoch;

  String get displayName => deviceName.isNotEmpty ? deviceName : lanIp;
  String get osLabel => _formatOsLabel(os);

  factory LanPeer.fromJson(Map<String, dynamic> json) {
    return LanPeer(
      deviceId: _asString(json['device_id']),
      deviceName: _asString(json['device_name']),
      os: _asString(json['os']),
      lanIp: _asString(json['lan_ip']),
      peerFsPort: _asInt(json['peer_fs_port'], 48025),
      sunshinePort: _asInt(json['sunshine_port'], 47989),
      version: _asString(json['version']),
      lastSeenEpoch: _asInt(json['last_seen_epoch']),
    );
  }
}

@immutable
class IncomingLanPairRequest {
  const IncomingLanPairRequest({
    required this.requestId,
    required this.code,
    this.requesterDeviceId = '',
    this.requesterName = '',
    this.requesterOs = '',
    this.requesterIp = '',
    this.createdAtEpoch = 0,
    this.expiresInSec = 90,
  });

  final String requestId;
  final String code;
  final String requesterDeviceId;
  final String requesterName;
  final String requesterOs;
  final String requesterIp;
  final int createdAtEpoch;
  final int expiresInSec;

  String get displayName => requesterName.isNotEmpty ? requesterName : requesterIp;
  String get osLabel => _formatOsLabel(requesterOs);
  String get formattedCode => _formatSixDigitCode(code);

  factory IncomingLanPairRequest.fromJson(Map<String, dynamic> json) {
    return IncomingLanPairRequest(
      requestId: _asString(json['request_id']),
      code: _asString(json['code']),
      requesterDeviceId: _asString(json['requester_device_id']),
      requesterName: _asString(json['requester_name']),
      requesterOs: _asString(json['requester_os']),
      requesterIp: _asString(json['requester_ip']),
      createdAtEpoch: _asInt(json['created_at_epoch']),
      expiresInSec: _asInt(json['expires_in_sec'], 90),
    );
  }
}

@immutable
class LanPeersPayload {
  const LanPeersPayload({
    this.peers = const <LanPeer>[],
    this.pendingIncoming = const <IncomingLanPairRequest>[],
    this.localIp = '',
    this.localName = '',
    this.localPeerFsPort = 48025,
  });

  final List<LanPeer> peers;
  final List<IncomingLanPairRequest> pendingIncoming;
  final String localIp;
  final String localName;
  final int localPeerFsPort;

  factory LanPeersPayload.fromJson(Map<String, dynamic> json) {
    return LanPeersPayload(
      peers: _asModelList(json['peers'], LanPeer.fromJson),
      pendingIncoming: _asModelList(json['pending_incoming'], IncomingLanPairRequest.fromJson),
      localIp: _asString(json['local_ip']),
      localName: _asString(json['local_name']),
      localPeerFsPort: _asInt(json['local_peer_fs_port'] ?? json['peer_fs_port'], 48025),
    );
  }
}

@immutable
class LanPairChallenge {
  const LanPairChallenge({
    required this.requestId,
    required this.code,
    this.hostName = '',
    this.hostOs = '',
    required this.lanIp,
    this.peerFsPort = 48025,
    this.expiresInSec = 90,
  });

  final String requestId;
  final String code;
  final String hostName;
  final String hostOs;
  final String lanIp;
  final int peerFsPort;
  final int expiresInSec;

  String get displayName => hostName.isNotEmpty ? hostName : lanIp;
  String get osLabel => _formatOsLabel(hostOs);
  String get formattedCode => _formatSixDigitCode(code);

  factory LanPairChallenge.fromJson(Map<String, dynamic> json) {
    return LanPairChallenge(
      requestId: _asString(json['request_id']),
      code: _asString(json['code']),
      hostName: _asString(json['host_name']),
      hostOs: _asString(json['host_os']),
      lanIp: _asString(json['lan_ip']),
      peerFsPort: _asInt(json['peer_fs_port'], 48025),
      expiresInSec: _asInt(json['expires_in_sec'], 90),
    );
  }
}

@immutable
class LanPairPollResult {
  const LanPairPollResult({
    required this.status,
    this.hostId = '',
    this.hostName = '',
    this.hostOs = '',
    this.host,
    this.error = '',
  });

  final String status; // 'pending' | 'approved' | 'rejected' | 'expired'
  final String hostId;
  final String hostName;
  final String hostOs;
  final HostConfig? host;
  final String error;

  bool get isPending => status == 'pending';
  bool get isApproved => status == 'approved';
  bool get isRejected => status == 'rejected';
  bool get isExpired => status == 'expired';

  factory LanPairPollResult.fromJson(Map<String, dynamic> json) {
    final hostRaw = json['host'];
    return LanPairPollResult(
      status: _asString(json['status'], 'expired'),
      hostId: _asString(json['host_id']),
      hostName: _asString(json['host_name']),
      hostOs: _asString(json['host_os']),
      host: hostRaw is Map ? HostConfig.fromJson(_asMap(hostRaw)) : null,
      error: _asString(json['error']),
    );
  }
}

// ---------------------------------------------------------------------------
// Zero-SSH Persistent OS PTY Terminal Models
// ---------------------------------------------------------------------------

List<int> _decodeBase64Tolerant(String b64) {
  if (b64.isEmpty) return const <int>[];
  try {
    return base64Decode(b64);
  } catch (_) {
    return const <int>[];
  }
}

@immutable
class PtySessionInfo {
  const PtySessionInfo({
    required this.sessionId,
    this.title = '',
    this.cols = 80,
    this.rows = 24,
    this.alive = true,
    this.exitCode,
    this.cursor = 0,
    this.createdAt = 0,
  });

  final String sessionId;
  final String title;
  final int cols;
  final int rows;
  final bool alive;
  final int? exitCode;
  final int cursor;
  final int createdAt;

  String get displayTitle => title.isNotEmpty ? title : sessionId;

  factory PtySessionInfo.fromJson(Map<String, dynamic> json) {
    return PtySessionInfo(
      sessionId: _asString(json['session_id']),
      title: _asString(json['title']),
      cols: _asInt(json['cols'], 80),
      rows: _asInt(json['rows'], 24),
      alive: _asBool(json['alive'], true),
      exitCode: _asNullableInt(json['exit_code']),
      cursor: _asInt(json['cursor']),
      createdAt: _asInt(json['created_at']),
    );
  }
}

@immutable
class PtyOpenResult {
  const PtyOpenResult({
    required this.sessionId,
    this.title = '',
    this.cols = 80,
    this.rows = 24,
    this.alive = true,
    this.baseOffset = 0,
    this.cursor = 0,
    this.dataB64 = '',
  });

  final String sessionId;
  final String title;
  final int cols;
  final int rows;
  final bool alive;
  final int baseOffset;
  final int cursor;
  final String dataB64;

  List<int> decodeBytes() => _decodeBase64Tolerant(dataB64);

  String decodeUtf8() {
    final bytes = decodeBytes();
    if (bytes.isEmpty) return '';
    return utf8.decode(bytes, allowMalformed: true);
  }

  factory PtyOpenResult.fromJson(Map<String, dynamic> json) {
    return PtyOpenResult(
      sessionId: _asString(json['session_id']),
      title: _asString(json['title']),
      cols: _asInt(json['cols'], 80),
      rows: _asInt(json['rows'], 24),
      alive: _asBool(json['alive'], true),
      baseOffset: _asInt(json['base_offset']),
      cursor: _asInt(json['cursor']),
      dataB64: _asString(json['data_b64']),
    );
  }
}

@immutable
class PtyPollResult {
  const PtyPollResult({
    required this.sessionId,
    this.cursor = 0,
    this.dataB64 = '',
    this.alive = true,
    this.exitCode,
  });

  final String sessionId;
  final int cursor;
  final String dataB64;
  final bool alive;
  final int? exitCode;

  List<int> decodeBytes() => _decodeBase64Tolerant(dataB64);

  String decodeUtf8() {
    final bytes = decodeBytes();
    if (bytes.isEmpty) return '';
    return utf8.decode(bytes, allowMalformed: true);
  }

  factory PtyPollResult.fromJson(Map<String, dynamic> json) {
    return PtyPollResult(
      sessionId: _asString(json['session_id']),
      cursor: _asInt(json['cursor']),
      dataB64: _asString(json['data_b64']),
      alive: _asBool(json['alive'], true),
      exitCode: _asNullableInt(json['exit_code']),
    );
  }
}

// ---------------------------------------------------------------------------
// Stream Stall Recovery, Diagnostics Export & LAN QR Pairing Deep-Links
// ---------------------------------------------------------------------------

@immutable
class StreamStallAlert {
  const StreamStallAlert({
    this.hostId = '',
    this.hostAlias = '',
    this.reason = '',
    this.stallMs,
    this.detectedAtEpoch = 0,
    this.message = '',
  });

  final String hostId;
  final String hostAlias;
  final String reason;
  final int? stallMs;
  final int detectedAtEpoch;
  final String message;

  factory StreamStallAlert.fromJson(Map<String, dynamic> json) {
    final nested = json['alert'] is Map
        ? _asMap(json['alert'])
        : (json['data'] is Map ? _asMap(json['data']) : json);
    final rawStallMs = _asNullableInt(nested['stall_ms'] ?? json['stall_ms']);
    final rawStallSec = _asNullableInt(nested['stall_sec'] ?? json['stall_sec']);
    return StreamStallAlert(
      hostId: _asString(nested['host_id'], _asString(json['host_id'])),
      hostAlias: _asString(
        nested['host_alias'] ?? nested['host_name'],
        _asString(json['host_alias'] ?? json['host_name']),
      ),
      reason: _asString(nested['reason'], _asString(json['reason'])),
      stallMs: rawStallMs ?? (rawStallSec != null ? rawStallSec * 1000 : null),
      detectedAtEpoch: _asInt(
        nested['detected_at_epoch'] ??
            nested['timestamp'] ??
            nested['ts'] ??
            json['detected_at_epoch'] ??
            json['ts'],
      ),
      message: _asString(
        nested['message'],
        _asString(json['message'], _asString(nested['reason'], _asString(json['reason']))),
      ),
    );
  }
}

@immutable
class DiagnosticsExportResult {
  const DiagnosticsExportResult({
    required this.path,
    this.bytes = 0,
    this.message = '',
  });

  final String path;
  final int bytes;
  final String message;

  factory DiagnosticsExportResult.fromJson(Map<String, dynamic> json) {
    final src = json['result'] is Map ? _asMap(json['result']) : json;
    var msg = _asString(src['message'], _asString(json['message']));
    if (msg.isEmpty && src['summary'] is String) {
      msg = src['summary'] as String;
    } else if (msg.isEmpty && src['summary'] is Map) {
      final sum = _asMap(src['summary']);
      final count = _asInt(sum['files_count'] ?? sum['file_count']);
      if (count > 0) {
        msg = 'Exported $count files';
      }
    }
    return DiagnosticsExportResult(
      path: _asString(src['path'], _asString(src['file_path'])),
      bytes: _asInt(src['bytes'] ?? src['size_bytes'] ?? src['size']),
      message: msg,
    );
  }
}

@immutable
class LanPairDeepLink {
  const LanPairDeepLink({
    required this.ip,
    this.port = 48025,
    this.name = '',
  });

  final String ip;
  final int port;
  final String name;

  String toUriString() => buildLanPairDeepLink(ip: ip, port: port, name: name);
}

/// Builds a canonical `nodedeck://lan-pair?ip=<ip>&port=<port>&name=<name>` URI.
String buildLanPairDeepLink({
  required String ip,
  int port = 48025,
  String name = '',
}) {
  final cleanIp = ip.trim();
  final validPort = (port >= 1024 && port <= 65535) ? port : 48025;
  final cleanName = name.trim();
  final params = <String, String>{
    'ip': cleanIp,
    'port': '$validPort',
    if (cleanName.isNotEmpty) 'name': cleanName,
  };
  return Uri(
    scheme: 'nodedeck',
    host: 'lan-pair',
    queryParameters: params,
  ).toString();
}

/// Parses a `nodedeck://lan-pair?ip=<ip>&port=48025&name=<name>` deep-link URI.
///
/// Returns `null` when [raw] is not a valid NodeDeck LAN pairing link or lacks
/// a usable IP/host address.
LanPairDeepLink? parseLanPairDeepLink(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;

  final uri = Uri.tryParse(trimmed);
  if (uri == null) return null;
  if (uri.scheme.toLowerCase() != 'nodedeck') return null;

  final host = uri.host.toLowerCase();
  final normalizedPath = uri.path.replaceAll(RegExp(r'^/+|/+$'), '').toLowerCase();
  final isLanPair = host == 'lan-pair' || (host.isEmpty && normalizedPath == 'lan-pair');
  if (!isLanPair) return null;

  final ip = (uri.queryParameters['ip'] ?? '').trim();
  if (ip.isEmpty) return null;

  final rawPort = int.tryParse((uri.queryParameters['port'] ?? '').trim());
  final port = (rawPort != null && rawPort >= 1024 && rawPort <= 65535) ? rawPort : 48025;
  final name = (uri.queryParameters['name'] ?? '').trim();

  return LanPairDeepLink(
    ip: ip,
    port: port,
    name: name,
  );
}

// ---------------------------------------------------------------------------
// Unified In-Flutter Texture Stream Session & Remote Mic Models
// ---------------------------------------------------------------------------

@immutable
class StreamTelemetry {
  const StreamTelemetry({
    this.fps = 0.0,
    this.rttMs = 0.0,
    this.decodeMs = 0.0,
    this.bitrateMbps = 0.0,
    this.codec = '',
    this.width = 0,
    this.height = 0,
    this.dropped = 0,
  });

  final double fps;
  final double rttMs;
  final double decodeMs;
  final double bitrateMbps;
  final String codec;
  final int width;
  final int height;
  final int dropped;

  bool get hasMetrics =>
      fps > 0 || rttMs > 0 || bitrateMbps > 0 || codec.isNotEmpty || (width > 0 && height > 0);

  double get aspectRatio => (width > 0 && height > 0) ? (width / height) : (16.0 / 9.0);

  String formatCompactBadge() {
    final parts = <String>[];
    if (fps > 0) parts.add('${fps.round()} FPS');
    if (rttMs > 0) parts.add('${rttMs.round()}ms');
    if (codec.isNotEmpty) parts.add(codec.toUpperCase());
    if (bitrateMbps > 0) parts.add('${bitrateMbps.toStringAsFixed(1)} Mbps');
    return parts.join(' · ');
  }

  factory StreamTelemetry.fromJson(Map<String, dynamic> json) {
    final mbpsRaw = _asDouble(json['bitrate_mbps'] ?? json['bitrateMbps']);
    final kbpsRaw = _asDouble(json['bitrate_kbps'] ?? json['bitrateKbps']);
    final bitrateMbps = mbpsRaw > 0 ? mbpsRaw : (kbpsRaw > 0 ? kbpsRaw / 1000.0 : 0.0);
    return StreamTelemetry(
      fps: _asDouble(json['fps']),
      rttMs: _asDouble(json['rtt_ms'] ?? json['rttMs']),
      decodeMs: _asDouble(json['decode_ms'] ?? json['decodeMs']),
      bitrateMbps: bitrateMbps,
      codec: _asString(json['codec']),
      width: _asInt(json['width']),
      height: _asInt(json['height']),
      dropped: _asInt(json['dropped']),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'fps': fps,
        'rtt_ms': rttMs,
        'decode_ms': decodeMs,
        'bitrate_mbps': bitrateMbps,
        'codec': codec,
        'width': width,
        'height': height,
        'dropped': dropped,
      };

  StreamTelemetry copyWith({
    double? fps,
    double? rttMs,
    double? decodeMs,
    double? bitrateMbps,
    String? codec,
    int? width,
    int? height,
    int? dropped,
  }) {
    return StreamTelemetry(
      fps: fps ?? this.fps,
      rttMs: rttMs ?? this.rttMs,
      decodeMs: decodeMs ?? this.decodeMs,
      bitrateMbps: bitrateMbps ?? this.bitrateMbps,
      codec: codec ?? this.codec,
      width: width ?? this.width,
      height: height ?? this.height,
      dropped: dropped ?? this.dropped,
    );
  }
}

@immutable
class StreamPrepareResult {
  const StreamPrepareResult({
    this.ok = true,
    this.mode = 'embedded_texture',
    this.sessionId = '',
    this.hostId = '',
    this.hostAlias = '',
    this.texturePort = 0,
    this.width = 1920,
    this.height = 1080,
    this.fps = 60,
    this.codec = '',
    this.displayMode = 'primary',
    this.message = '',
    this.promptRemember = false,
    this.code = '',
    this.error = '',
    this.nativeLaunch,
  });

  final bool ok;
  final String mode; // 'embedded_texture' | 'native_mobile_texture' | 'external_window'
  final String sessionId;
  final String hostId;
  final String hostAlias;
  final int texturePort;
  final int width;
  final int height;
  final int fps;
  final String codec;
  final String displayMode; // 'primary' | 'extend' | 'virtual_only'
  final String message;
  final bool promptRemember;
  final String code;
  final String error;
  final Map<String, dynamic>? nativeLaunch;

  bool get isEmbeddedTexture => mode == 'embedded_texture';
  bool get isNativeMobileTexture => mode == 'native_mobile_texture' && nativeLaunch != null;
  bool get isExternalWindow => mode == 'external_window';

  static String normalizeDisplayMode(String raw, {bool secondaryDisplay = false}) {
    switch (raw.trim().toLowerCase()) {
      case 'extend':
      case 'extend_virtual':
      case 'extend-virtual':
      case 'secondary':
        return 'extend';
      case 'virtual_only':
      case 'virtual-only':
      case 'only_virtual':
      case 'only-virtual':
      case 'isolated':
        return 'virtual_only';
      case 'primary':
      case 'off':
      case 'disabled':
        return 'primary';
      default:
        return secondaryDisplay ? 'extend' : 'primary';
    }
  }

  factory StreamPrepareResult.fromJson(Map<String, dynamic> json) {
    final secondary = _asBool(json['secondary_display']);
    return StreamPrepareResult(
      ok: _asBool(json['ok'], true),
      mode: _asString(json['mode'], 'embedded_texture'),
      sessionId: _asString(json['session_id']),
      hostId: _asString(json['host_id']),
      hostAlias: _asString(json['host_alias'], _asString(json['host_name'])),
      texturePort: _asInt(json['texture_port']),
      width: _asInt(json['width'], 1920),
      height: _asInt(json['height'], 1080),
      fps: _asInt(json['fps'], 60),
      codec: _asString(json['codec']),
      displayMode: normalizeDisplayMode(
        _asString(json['display_mode']),
        secondaryDisplay: secondary,
      ),
      message: _asString(json['message']),
      promptRemember: _asBool(json['prompt_remember']),
      code: _asString(json['code']),
      error: _asString(json['error']),
      nativeLaunch: json['native_launch'] is Map
          ? (json['native_launch'] as Map<dynamic, dynamic>)
              .map((k, v) => MapEntry(k.toString(), v))
          : null,
    );
  }
}

@immutable
class RemoteMicStatus {
  const RemoteMicStatus({
    this.ok = true,
    this.active = false,
    this.hostId = '',
    this.hostAlias = '',
    this.sampleRate = 48000,
    this.channels = 1,
    this.codec = 'opus',
    this.deviceName = '',
    this.level = 0.0,
    this.packetsTx = 0,
    this.message = '',
    this.error = '',
  });

  final bool ok;
  final bool active;
  final String hostId;
  final String hostAlias;
  final int sampleRate;
  final int channels;
  final String codec;
  final String deviceName;
  final double level;
  final int packetsTx;
  final String message;
  final String error;

  factory RemoteMicStatus.fromJson(Map<String, dynamic> json) {
    final src = json['mic'] is Map ? _asMap(json['mic']) : json;
    return RemoteMicStatus(
      ok: _asBool(json['ok'], true),
      active: _asBool(src['active'] ?? src['running']),
      hostId: _asString(src['host_id']),
      hostAlias: _asString(src['host_alias']),
      sampleRate: _asInt(src['sample_rate'], 48000),
      channels: _asInt(src['channels'], 1),
      codec: _asString(src['codec'], 'pcm16'),
      deviceName: _asString(src['device_name'] ?? src['sink_name']),
      level: _asDouble(src['level']),
      packetsTx: _asInt(src['packets_tx']),
      message: _asString(src['message'], _asString(json['message'])),
      error: _asString(src['error'], _asString(json['error'])),
    );
  }
}
