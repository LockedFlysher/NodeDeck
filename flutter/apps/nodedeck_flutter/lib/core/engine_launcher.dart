import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Connection details for a running local `nodedeck-engine` instance.
class EngineConnectionInfo {
  const EngineConnectionInfo({
    required this.baseUrl,
    required this.token,
    this.ownedProcess,
  });

  final String baseUrl;
  final String token;
  final Process? ownedProcess;
}

/// Discovers, attaches to, or spawns the unified Rust `nodedeck-engine`
/// sidecar on macOS, Windows, and Linux.
class DesktopEngineLauncher {
  DesktopEngineLauncher({this.overrideStateDir});

  final String? overrideStateDir;

  String resolveStateDir() {
    if (overrideStateDir != null && overrideStateDir!.trim().isNotEmpty) {
      return overrideStateDir!.trim();
    }
    final envDir = Platform.environment['NODEDECK_STATE_DIR'];
    if (envDir != null && envDir.trim().isNotEmpty) {
      return envDir.trim();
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

  /// Attaches to an already-running engine (via env vars or `ui-port.txt` +
  /// `ui-token.txt`), or spawns `nodedeck-engine --headless` automatically.
  Future<EngineConnectionInfo> connectOrStart({
    Duration timeout = const Duration(seconds: 15),
  }) async {
    // 1. Explicit env override (hot-reload / automated tests)
    final envUrl = Platform.environment['NODEDECK_ENGINE_URL']?.trim();
    final envTok = Platform.environment['NODEDECK_ENGINE_TOKEN']?.trim();
    if (envUrl != null && envUrl.isNotEmpty && envTok != null && envTok.isNotEmpty) {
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

    // 3. Locate and spawn `nodedeck-engine`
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

  Future<bool> _probeEngine(String baseUrl, String token) async {
    final client = HttpClient()..connectionTimeout = const Duration(milliseconds: 800);
    try {
      final req = await client.getUrl(Uri.parse('$baseUrl/api/state'));
      req.headers.set('X-NodeDeck-UI-Token', token);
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
