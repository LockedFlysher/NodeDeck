import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import '../models/models.dart';

/// Formats any Dart/engine/platform exception into a clean, user-readable message
/// without leaking raw `EngineApiException(...)`, `PlatformException(...)`,
/// `Exception: `, or stringified JSON/Map payloads into UI toasts.
String ndFriendlyError(Object error, {String fallback = 'Operation failed'}) {
  String msg;
  if (error is EngineApiException) {
    msg = error.message.trim();
  } else {
    msg = error.toString().trim();
  }
  if (msg.isEmpty) return fallback;

  // Unwrap Flutter PlatformException(code, message, details, stacktrace)
  if (msg.startsWith('PlatformException(') && msg.endsWith(')')) {
    final inner = msg.substring('PlatformException('.length, msg.length - 1);
    final parts = inner.split(',');
    if (parts.length >= 2) {
      final candidate = parts[1].trim();
      if (candidate.isNotEmpty && candidate != 'null') {
        msg = candidate;
      } else if (parts[0].trim().isNotEmpty) {
        msg = parts[0].trim();
      }
    }
  }

  for (final prefix in const <String>[
    'EngineApiException: ',
    'FormatException: ',
    'StateError: ',
    'Exception: ',
  ]) {
    if (msg.startsWith(prefix)) {
      msg = msg.substring(prefix.length).trim();
    }
  }

  // Strip `EngineApiException(500, CODE): ` prefix if serialized via toString().
  final apiPrefix = RegExp(r'^EngineApiException\([^)]*\):\s*');
  if (apiPrefix.hasMatch(msg)) {
    msg = msg.replaceFirst(apiPrefix, '').trim();
  }

  // Guard against raw Map / JSON / Dart Instance dumps leaking into user toasts.
  if ((msg.startsWith('{') && msg.endsWith('}')) ||
      (msg.startsWith('[') && msg.endsWith(']')) ||
      msg.startsWith('Instance of ')) {
    return fallback;
  }

  if (msg.length > 240) {
    msg = '${msg.substring(0, 237)}...';
  }
  return msg.isEmpty ? fallback : msg;
}

/// Typed exception raised when `nodedeck-engine` returns HTTP >= 400 or `{ "ok": false }`.
class EngineApiException implements Exception {
  const EngineApiException({
    required this.statusCode,
    required this.code,
    required this.message,
    this.payload = const <String, dynamic>{},
  });

  final int statusCode;
  final String code;
  final String message;
  final Map<String, dynamic> payload;

  bool get isHostAuthRequired => code == 'HOST_AUTH_REQUIRED';
  bool get isHostStreamBusy => code == 'HOST_STREAM_BUSY';
  bool get isLocalStreamActive => code == 'LOCAL_STREAM_ACTIVE';
  bool get isPermissionDenied => code == 'MACOS_PERMISSION_DENIED';
  bool get isProtectedPath => code == 'PROTECTED_PATH';
  bool get isRemoteUpdateUnsupported => code == 'REMOTE_UPDATE_UNSUPPORTED';
  bool get isUnauthorized => statusCode == 401;

  @override
  String toString() =>
      code.isNotEmpty ? 'EngineApiException($statusCode, $code): $message' : 'EngineApiException($statusCode): $message';
}

/// Abstract transport boundary between [NdAppStore] and `nodedeck-engine`.
///
/// Enables deterministic unit testing with an in-memory mock transport while
/// production desktop/mobile shells use [HttpEngineTransport].
abstract class EngineTransport {
  Future<Map<String, dynamic>> call(
    String method,
    String path, [
    Map<String, dynamic>? body,
  ]);

  Stream<EngineEvent> events();

  Future<void> dispose();
}

/// Pure `dart:io` [HttpClient] transport communicating with the local
/// `nodedeck-engine` HTTP API and `/api/events` SSE event stream.
///
/// Zero third-party HTTP dependencies — compiles offline cleanly.
class HttpEngineTransport implements EngineTransport {
  HttpEngineTransport({
    required String baseUrl,
    required this.uiToken,
    this.requestTimeout = const Duration(seconds: 30),
    this.pollFallbackInterval = const Duration(seconds: 5),
    HttpClient? httpClient,
  })  : baseUrl = baseUrl.endsWith('/') ? baseUrl.substring(0, baseUrl.length - 1) : baseUrl,
        _client = httpClient ?? _createDefaultClient();

  final String baseUrl;
  final String uiToken;
  final Duration requestTimeout;
  final Duration pollFallbackInterval;
  final HttpClient _client;

  final StreamController<EngineEvent> _eventController =
      StreamController<EngineEvent>.broadcast();

  bool _disposed = false;
  bool _sseLoopStarted = false;
  bool _sseConnected = false;
  Timer? _fallbackPollTimer;
  HttpClientRequest? _activeSseRequest;
  StreamSubscription<String>? _activeSseSub;

  static HttpClient _createDefaultClient() {
    final c = HttpClient();
    c.connectionTimeout = const Duration(seconds: 10);
    // Loopback API must never route through an HTTP system proxy.
    c.findProxy = (_) => 'DIRECT';
    return c;
  }

  Duration _timeoutFor(String normalizedPath) {
    if (normalizedPath == '/api/local_host/activate_full') {
      return const Duration(seconds: 180);
    }
    if (normalizedPath == '/api/hosts/pair-pin') {
      return const Duration(seconds: 130);
    }
    if (normalizedPath.startsWith('/api/stream/') ||
        normalizedPath == '/api/host/wake' ||
        normalizedPath == '/api/mounts/mount' ||
        normalizedPath == '/api/update/check' ||
        normalizedPath == '/api/encoder/save' ||
        normalizedPath.startsWith('/api/account/')) {
      return const Duration(seconds: 90);
    }
    return requestTimeout;
  }

  void _emitTransportStatus(bool connected) {
    if (_disposed || _eventController.isClosed) return;
    _eventController.add(
      EngineEvent(
        type: 'transport_status',
        data: <String, dynamic>{'connected': connected},
        receivedAt: DateTime.now(),
      ),
    );
  }

  @override
  Future<Map<String, dynamic>> call(
    String method,
    String path, [
    Map<String, dynamic>? body,
  ]) async {
    if (_disposed) {
      throw const EngineApiException(
        statusCode: 0,
        code: 'TRANSPORT_DISPOSED',
        message: 'Engine transport has been disposed',
      );
    }

    final normalizedPath = path.startsWith('/') ? path : '/$path';
    final uri = Uri.parse('$baseUrl$normalizedPath');
    final timeout = _timeoutFor(normalizedPath);

    try {
      final request = await _client.openUrl(method.toUpperCase(), uri).timeout(timeout);
      request.headers.set('X-NodeDeck-UI-Token', uiToken);
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');

      if (body != null) {
        final encoded = utf8.encode(jsonEncode(body));
        request.headers.set(HttpHeaders.contentTypeHeader, 'application/json; charset=utf-8');
        request.contentLength = encoded.length;
        request.add(encoded);
      } else if (method.toUpperCase() == 'POST') {
        request.headers.set(HttpHeaders.contentTypeHeader, 'application/json; charset=utf-8');
        request.contentLength = 2;
        request.add(const <int>[0x7B, 0x7D]); // '{}'
      }

      final response = await request.close().timeout(timeout);
      final rawText = await response.transform(utf8.decoder).join().timeout(timeout);
      _emitTransportStatus(true);

      Map<String, dynamic> decoded = const <String, dynamic>{};
      if (rawText.trim().isNotEmpty) {
        final parsed = jsonDecode(rawText);
        if (parsed is Map<String, dynamic>) {
          decoded = parsed;
        } else if (parsed is Map) {
          decoded = parsed.map((k, v) => MapEntry(k.toString(), v));
        } else {
          decoded = <String, dynamic>{'data': parsed};
        }
      }

      final okField = decoded['ok'];
      final failed = response.statusCode >= 400 || okField == false;
      if (failed) {
        final rawCode = decoded['code'];
        final code = rawCode is String ? rawCode : '';
        final rawErr = decoded['error'] ?? decoded['message'];
        final errMsg = (rawErr is String && rawErr.trim().isNotEmpty)
            ? rawErr.trim()
            : 'HTTP ${response.statusCode}';
        throw EngineApiException(
          statusCode: response.statusCode,
          code: code,
          message: errMsg,
          payload: decoded,
        );
      }
      return decoded;
    } on EngineApiException {
      rethrow;
    } on TimeoutException {
      throw EngineApiException(
        statusCode: 408,
        code: 'TIMEOUT',
        message: '操作超时（${timeout.inSeconds}s），请稍后重试',
      );
    } on SocketException catch (e) {
      _emitTransportStatus(false);
      throw EngineApiException(
        statusCode: 0,
        code: 'ENGINE_UNREACHABLE',
        message: '本地服务连接中断：${e.message}',
      );
    } on FormatException catch (e) {
      throw EngineApiException(
        statusCode: 500,
        code: 'INVALID_JSON',
        message: 'Invalid JSON response from $normalizedPath: ${e.message}',
      );
    }
  }

  @override
  Stream<EngineEvent> events() {
    if (!_sseLoopStarted && !_disposed) {
      _sseLoopStarted = true;
      _startFallbackPollTimer();
      unawaited(_runSseLoop());
    }
    return _eventController.stream;
  }

  void _startFallbackPollTimer() {
    _fallbackPollTimer?.cancel();
    _fallbackPollTimer = Timer.periodic(pollFallbackInterval, (_) {
      if (_disposed || _sseConnected || _eventController.isClosed) return;
      _eventController.add(
        EngineEvent(
          type: 'poll_tick',
          receivedAt: DateTime.now(),
        ),
      );
    });
  }

  Future<void> _runSseLoop() async {
    var attempt = 0;
    while (!_disposed && !_eventController.isClosed) {
      final encodedTok = Uri.encodeQueryComponent(uiToken);
      final uri = Uri.parse('$baseUrl/api/events?token=$encodedTok');
      try {
        final req = await _client.getUrl(uri).timeout(const Duration(seconds: 10));
        _activeSseRequest = req;
        req.headers.set('X-NodeDeck-UI-Token', uiToken);
        req.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
        req.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');

        final resp = await req.close().timeout(const Duration(seconds: 10));
        if (resp.statusCode != 200) {
          await resp.drain<void>();
          throw HttpException('SSE HTTP ${resp.statusCode}', uri: uri);
        }

        _sseConnected = true;
        _emitTransportStatus(true);
        attempt = 0;

        String currentEvent = 'message';
        String? currentId;
        final dataLines = <String>[];

        void flushFrame() {
          if (dataLines.isEmpty) return;
          final rawData = dataLines.join('\n');
          dataLines.clear();

          Map<String, dynamic> payload = const <String, dynamic>{};
          try {
            final parsed = jsonDecode(rawData);
            if (parsed is Map<String, dynamic>) {
              payload = parsed;
            } else if (parsed is Map) {
              payload = parsed.map((k, v) => MapEntry(k.toString(), v));
            } else {
              payload = <String, dynamic>{'value': parsed};
            }
          } catch (_) {
            payload = <String, dynamic>{'raw': rawData};
          }

          if (!_eventController.isClosed) {
            _eventController.add(
              EngineEvent(
                type: currentEvent.isEmpty ? 'message' : currentEvent,
                data: payload,
                id: currentId,
                receivedAt: DateTime.now(),
              ),
            );
          }
          currentEvent = 'message';
        }

        final lineStream = resp.transform(utf8.decoder).transform(const LineSplitter());
        final completer = Completer<void>();
        _activeSseSub = lineStream.listen(
          (line) {
            if (line.isEmpty) {
              flushFrame();
              return;
            }
            if (line.startsWith(':')) {
              return; // SSE keepalive comment
            }
            if (line.startsWith('event:')) {
              currentEvent = line.substring(6).trim();
            } else if (line.startsWith('id:')) {
              currentId = line.substring(3).trim();
            } else if (line.startsWith('data:')) {
              dataLines.add(line.substring(5).trimLeft());
            }
          },
          onDone: () {
            flushFrame();
            if (!completer.isCompleted) completer.complete();
          },
          onError: (_) {
            if (!completer.isCompleted) completer.complete();
          },
          cancelOnError: true,
        );

        await completer.future;
      } catch (_) {
        // Reconnect with exponential backoff; fallback timer handles polling in the meantime.
      } finally {
        final wasConnected = _sseConnected;
        _sseConnected = false;
        if (wasConnected) {
          _emitTransportStatus(false);
        }
        _activeSseRequest = null;
        await _activeSseSub?.cancel();
        _activeSseSub = null;
      }

      if (_disposed) break;
      final backoffSecs = math.min(15, 1 << math.min(attempt, 4));
      attempt++;
      await Future<void>.delayed(Duration(seconds: backoffSecs));
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _sseConnected = false;
    _fallbackPollTimer?.cancel();
    _fallbackPollTimer = null;
    try {
      _activeSseRequest?.abort();
    } catch (_) {}
    await _activeSseSub?.cancel();
    _activeSseSub = null;
    _client.close(force: true);
    if (!_eventController.isClosed) {
      await _eventController.close();
    }
  }
}
