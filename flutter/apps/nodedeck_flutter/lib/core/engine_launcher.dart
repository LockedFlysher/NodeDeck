import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

/// Connection details for a running local `nodedeck-engine` instance.
class EngineConnectionInfo {
  const EngineConnectionInfo({
    required this.baseUrl,
    required this.token,
    this.ownedProcess,
    this.isEmbeddedMobile = false,
  });

  final String baseUrl;
  final String token;
  final Process? ownedProcess;
  final bool isEmbeddedMobile;
}

/// Discovers, attaches to, or spawns the unified Rust `nodedeck-engine`
/// sidecar on macOS, Windows, and Linux, or connects to an engine URL /
/// local embedded loopback bridge on iOS and Android without spawning
/// desktop subprocess binaries.
class DesktopEngineLauncher {
  DesktopEngineLauncher({
    this.overrideStateDir,
    this.isMobileOverride,
  });

  final String? overrideStateDir;
  final bool? isMobileOverride;

  static const String _dartDefineUrl = String.fromEnvironment('NODEDECK_ENGINE_URL');
  static const String _dartDefineToken = String.fromEnvironment('NODEDECK_ENGINE_TOKEN');
  static const MethodChannel _mobileEngineChannel =
      MethodChannel('com.nodedeck.app/engine');

  /// Standard loopback ports probed for an embedded mobile engine bridge.
  static const List<int> mobileLoopbackPorts = <int>[47980, 47988];

  bool get isMobilePlatform =>
      isMobileOverride ?? (Platform.isIOS || Platform.isAndroid);

  String resolveStateDir() {
    if (overrideStateDir != null && overrideStateDir!.trim().isNotEmpty) {
      return overrideStateDir!.trim();
    }
    final envDir = Platform.environment['NODEDECK_STATE_DIR'];
    if (envDir != null && envDir.trim().isNotEmpty) {
      return envDir.trim();
    }
    if (isMobilePlatform) {
      final home = Platform.environment['HOME'];
      if (home != null && home.trim().isNotEmpty) {
        return Platform.isIOS
            ? '$home/Documents/NodeDeck'
            : '$home/nodedeck';
      }
      return '${Directory.systemTemp.path}${Platform.pathSeparator}nodedeck';
    }
    final home =
        Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'] ?? '.';
    if (Platform.isMacOS) {
      return '$home/Library/Application Support/NodeDeck';
    }
    if (Platform.isWindows) {
      final appData = Platform.environment['APPDATA'] ?? '$home\\AppData\\Roaming';
      return '$appData\\NodeDeck';
    }
    final xdg = Platform.environment['XDG_CONFIG_HOME'] ?? '$home/.config';
    return '$xdg/nodedeck';
  }

  /// Persists a user-configured engine endpoint for mobile reconnects.
  Future<void> saveMobileEngineEndpoint(String baseUrl, String token) async {
    final normalized = _normalizeBaseUrl(baseUrl);
    if (normalized.isEmpty) return;
    try {
      final stateDir = Directory(resolveStateDir());
      if (!await stateDir.exists()) {
        await stateDir.create(recursive: true);
      }
      final file = File('${stateDir.path}${Platform.pathSeparator}mobile-engine.json');
      await file.writeAsString(
        jsonEncode(<String, String>{
          'base_url': normalized,
          'token': token.trim(),
        }),
      );
    } catch (_) {
      // Non-fatal on read-only/sandboxed mobile test paths.
    }
  }

  String _normalizeBaseUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    final withScheme = trimmed.startsWith('http://') || trimmed.startsWith('https://')
        ? trimmed
        : 'http://$trimmed';
    return withScheme.endsWith('/')
        ? withScheme.substring(0, withScheme.length - 1)
        : withScheme;
  }

  /// Attaches to an already-running engine (via explicit URL, env vars,
  /// `--dart-define`, saved mobile config, or `ui-port.txt` + `ui-token.txt`).
  ///
  /// On desktop (macOS/Windows/Linux), spawns `nodedeck-engine --headless` if
  /// no existing instance is reachable. On mobile (iOS/Android), probes the
  /// configured endpoint and local embedded loopback bridge without spawning
  /// any subprocess binary.
  Future<EngineConnectionInfo> connectOrStart({
    Duration timeout = const Duration(seconds: 15),
    String? engineUrl,
    String? engineToken,
  }) async {
    // 0. Explicit runtime endpoint (e.g. entered in mobile connection settings)
    final explicitUrl = _normalizeBaseUrl(engineUrl ?? '');
    if (explicitUrl.isNotEmpty) {
      final tok = (engineToken ?? '').trim();
      if (await _probeEngine(explicitUrl, tok)) {
        if (isMobilePlatform) {
          await saveMobileEngineEndpoint(explicitUrl, tok);
        }
        return EngineConnectionInfo(baseUrl: explicitUrl, token: tok);
      }
      throw StateError('Could not reach NodeDeck engine at $explicitUrl');
    }

    // 1. Explicit env / dart-define override (hot-reload / mobile / automated tests)
    final envUrl = _normalizeBaseUrl(
      Platform.environment['NODEDECK_ENGINE_URL'] ?? _dartDefineUrl,
    );
    final envTok = (Platform.environment['NODEDECK_ENGINE_TOKEN'] ?? _dartDefineToken).trim();
    if (envUrl.isNotEmpty) {
      if (await _probeEngine(envUrl, envTok)) {
        return EngineConnectionInfo(baseUrl: envUrl, token: envTok);
      }
    }

    // 2. Existing healthy engine via state dir lockfiles (`ui-port.txt` + `ui-token.txt`)
    final stateDir = resolveStateDir();
    final existing = await _tryReadRunningLockfiles(stateDir);
    if (existing != null) {
      return existing;
    }

    // 3. Mobile (iOS / Android): auto-boot embedded in-process Rust engine via
    // MethodChannel("com.nodedeck.app/engine") before falling back to saved/loopback
    // endpoints. Never spawn a desktop subprocess binary.
    if (isMobilePlatform) {
      final embedded = await _tryStartEmbeddedMobileEngine(timeout: timeout);
      if (embedded != null) {
        return embedded;
      }
      final saved = await _tryReadSavedMobileEndpoint(stateDir);
      if (saved != null) {
        return saved;
      }
      for (final port in mobileLoopbackPorts) {
        final loopbackUrl = 'http://127.0.0.1:$port';
        if (await _probeEngine(loopbackUrl, envTok)) {
          return EngineConnectionInfo(baseUrl: loopbackUrl, token: envTok);
        }
      }
      throw StateError(
        'No local NodeDeck mobile bridge detected. '
        'Connect to a running NodeDeck engine URL or configure NODEDECK_ENGINE_URL.',
      );
    }

    // 4. Desktop: locate and spawn `nodedeck-engine`
    final binaryPath = _findEngineBinary();
    if (binaryPath == null) {
      throw StateError(
        'Could not locate nodedeck-engine binary. '
        'Build with `cargo build --release -p nodedeck-engine` or set NODEDECK_ENGINE_BIN.',
      );
    }

    final args = <String>['--headless', '--port', '0', '--state-dir', stateDir];

    final proc = await Process.start(binaryPath, args);
    final portCompleter = Completer<int>();
    final tokenCompleter = Completer<String>();
    final stderrLines = <String>[];

    proc.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
      final trimmed = line.trim();
      if (trimmed.startsWith('NODEDECK_PORT=')) {
        final p = int.tryParse(trimmed.substring('NODEDECK_PORT='.length).trim());
        if (p != null && p > 0 && !portCompleter.isCompleted) {
          portCompleter.complete(p);
        }
      } else if (trimmed.startsWith('NODEDECK_TOKEN=')) {
        final t = trimmed.substring('NODEDECK_TOKEN='.length).trim();
        if (t.isNotEmpty && !tokenCompleter.isCompleted) {
          tokenCompleter.complete(t);
        }
      }
    });

    proc.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
      if (stderrLines.length < 40) {
        stderrLines.add(line);
      }
    });

    unawaited(proc.exitCode.then((code) {
      if (!portCompleter.isCompleted) {
        portCompleter.completeError(
          StateError('nodedeck-engine exited early (code $code): ${stderrLines.join(" | ")}'),
        );
      }
      if (!tokenCompleter.isCompleted) {
        tokenCompleter.completeError(
          StateError('nodedeck-engine exited early (code $code)'),
        );
      }
    }));

    final deadline = DateTime.now().add(timeout);
    try {
      final port = await portCompleter.future.timeout(timeout);
      final remaining = deadline.difference(DateTime.now());
      final token = await tokenCompleter.future.timeout(
        remaining.isNegative ? const Duration(seconds: 2) : remaining,
      );
      final baseUrl = 'http://127.0.0.1:$port';
      for (var i = 0; i < 20; i++) {
        if (await _probeEngine(baseUrl, token)) {
          return EngineConnectionInfo(
            baseUrl: baseUrl,
            token: token,
            ownedProcess: proc,
          );
        }
        await Future<void>.delayed(const Duration(milliseconds: 120));
      }
      return EngineConnectionInfo(
        baseUrl: baseUrl,
        token: token,
        ownedProcess: proc,
      );
    } catch (_) {
      // Fallback: check if lockfiles appeared during boot
      final lockConn = await _tryReadRunningLockfiles(stateDir);
      if (lockConn != null) {
        return EngineConnectionInfo(
          baseUrl: lockConn.baseUrl,
          token: lockConn.token,
          ownedProcess: proc,
        );
      }
      proc.kill();
      rethrow;
    }
  }

  Future<EngineConnectionInfo?> _tryReadRunningLockfiles(String stateDir) async {
    final sep = Platform.pathSeparator;
    final portFile = File('$stateDir${sep}ui-port.txt');
    final tokenFile = File('$stateDir${sep}ui-token.txt');
    if (!await portFile.exists() || !await tokenFile.exists()) {
      return null;
    }
    try {
      final portStr = (await portFile.readAsString()).trim();
      final token = (await tokenFile.readAsString()).trim();
      final port = int.tryParse(portStr);
      if (port == null || port <= 0 || token.isEmpty) return null;
      final baseUrl = 'http://127.0.0.1:$port';
      if (await _probeEngine(baseUrl, token)) {
        return EngineConnectionInfo(baseUrl: baseUrl, token: token);
      }
    } catch (_) {
      return null;
    }
    return null;
  }

  Future<EngineConnectionInfo?> _tryStartEmbeddedMobileEngine({
    Duration timeout = const Duration(seconds: 15),
  }) async {
    try {
      final raw = await _mobileEngineChannel
          .invokeMethod<Map<Object?, Object?>>('startEngine')
          .timeout(timeout);
      if (raw == null) return null;
      final baseUrl = _normalizeBaseUrl((raw['baseUrl'] ?? '').toString());
      final token = (raw['token'] ?? '').toString().trim();
      if (baseUrl.isEmpty || token.isEmpty) return null;

      for (var i = 0; i < 12; i++) {
        if (await _probeEngine(baseUrl, token)) {
          return EngineConnectionInfo(
            baseUrl: baseUrl,
            token: token,
            isEmbeddedMobile: true,
          );
        }
        await Future<void>.delayed(const Duration(milliseconds: 120));
      }
      return null;
    } catch (_) {
      // MissingPluginException in host unit tests or unavailable native channel:
      // fall through cleanly to saved endpoint / loopback probes.
      return null;
    }
  }

  Future<EngineConnectionInfo?> _tryReadSavedMobileEndpoint(String stateDir) async {
    final file = File('$stateDir${Platform.pathSeparator}mobile-engine.json');
    if (!await file.exists()) return null;
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, dynamic>) return null;
      final baseUrl = _normalizeBaseUrl((decoded['base_url'] ?? '').toString());
      final token = (decoded['token'] ?? '').toString().trim();
      if (baseUrl.isEmpty) return null;
      if (await _probeEngine(baseUrl, token)) {
        return EngineConnectionInfo(baseUrl: baseUrl, token: token);
      }
    } catch (_) {
      return null;
    }
    return null;
  }

  Future<bool> _probeEngine(String baseUrl, String token) async {
    final client = HttpClient()..connectionTimeout = const Duration(milliseconds: 800);
    try {
      final req = await client.getUrl(Uri.parse('$baseUrl/api/state'));
      if (token.isNotEmpty) {
        req.headers.set('X-NodeDeck-UI-Token', token);
      }
      final res = await req.close().timeout(const Duration(milliseconds: 1200));
      await res.drain<void>();
      return res.statusCode == 200;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  String? _findEngineBinary() {
    final envBin = Platform.environment['NODEDECK_ENGINE_BIN']?.trim();
    if (envBin != null && envBin.isNotEmpty && File(envBin).existsSync()) {
      return envBin;
    }
    final exeName = Platform.isWindows ? 'nodedeck-engine.exe' : 'nodedeck-engine';
    final sep = Platform.pathSeparator;
    final resolvedExe = File(Platform.resolvedExecutable);
    final exeDir = resolvedExe.parent.path;

    final candidates = <String>[
      // Co-located inside app bundle / install dir
      '$exeDir$sep$exeName',
      // macOS .app/Contents/Helpers or Contents/MacOS
      if (Platform.isMacOS) '${resolvedExe.parent.parent.path}/Helpers/$exeName',
      if (Platform.isMacOS) '${resolvedExe.parent.parent.path}/MacOS/$exeName',
      if (Platform.isMacOS) '/Applications/NodeDeck.app/Contents/MacOS/$exeName',
      if (Platform.isLinux) '/opt/nodedeck/$exeName',
      // Dev repo relative paths (walking up from flutter/apps/nodedeck_flutter)
      'target${sep}release$sep$exeName',
      'target${sep}debug$sep$exeName',
      '..$sep..$sep..${sep}target${sep}release$sep$exeName',
      '..$sep..$sep..${sep}target${sep}debug$sep$exeName',
    ];

    // Also walk up from resolvedExecutable looking for repo root target/{release,debug}
    Directory? cursor = resolvedExe.parent;
    for (var depth = 0; depth < 10 && cursor != null; depth++) {
      candidates.add('${cursor.path}${sep}target${sep}release$sep$exeName');
      candidates.add('${cursor.path}${sep}target${sep}debug$sep$exeName');
      final parent = cursor.parent;
      if (parent.path == cursor.path) break;
      cursor = parent;
    }

    for (final path in candidates) {
      if (File(path).existsSync()) {
        return File(path).absolute.path;
      }
    }
    return null;
  }

  Future<void> shutdownOwned(EngineConnectionInfo? info) async {
    if (info?.isEmbeddedMobile == true) {
      try {
        await _mobileEngineChannel
            .invokeMethod<void>('stopEngine')
            .timeout(const Duration(seconds: 3));
      } catch (_) {
        // Ignore platform channel errors on teardown.
      }
      return;
    }
    final proc = info?.ownedProcess;
    if (proc == null) return;
    try {
      final client = HttpClient()..connectionTimeout = const Duration(milliseconds: 500);
      try {
        final req = await client.postUrl(Uri.parse('${info!.baseUrl}/api/app/quit'));
        req.headers.set('X-NodeDeck-UI-Token', info.token);
        req.headers.contentType = ContentType.json;
        req.write('{}');
        final res = await req.close().timeout(const Duration(seconds: 2));
        await res.drain<void>();
      } finally {
        client.close(force: true);
      }
      await proc.exitCode.timeout(const Duration(seconds: 3));
    } catch (_) {
      proc.kill(ProcessSignal.sigterm);
    }
  }
}
