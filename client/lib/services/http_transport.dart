import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import '../models/auth_models.dart';

enum NetworkPhase { opening, sending, headers, body }

enum NetworkErrorKind {
  socket,
  tls,
  http,
  deadline,
  cancelled,
  response,
  success,
}

/// Allowlisted metadata only: never retain exception text, URLs or payloads.
class NetworkDiagnostic {
  const NetworkDiagnostic(
    this.service,
    this.phase,
    this.kind,
    this.errorType,
    this.elapsed,
    this.at, {
    this.status,
  });
  final String service;
  final NetworkPhase phase;
  final NetworkErrorKind kind;
  final String errorType;
  final Duration elapsed;
  final DateTime at;
  final int? status;
}

class RequestCancellation {
  static final _scopeKey = Object();
  static RequestCancellation? get current =>
      Zone.current[_scopeKey] as RequestCancellation?;

  Future<T> run<T>(Future<T> Function() read) =>
      runZoned(read, zoneValues: {_scopeKey: this});

  final Set<void Function()> _listeners = {};
  bool _cancelled = false;
  bool get isCancelled => _cancelled;
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final listener in _listeners.toList()) {
      listener();
    }
    _listeners.clear();
  }
}

class TransportResponse {
  const TransportResponse(
    this.status,
    this.bytes,
    this.headers, {
    this.elapsed = Duration.zero,
  });
  final int status;
  final Uint8List bytes;
  final Map<String, String> headers;

  /// Time from opening the request until the full body was received.
  final Duration elapsed;

  /// Content-Range is the original size; Content-Length can be a partial range.
  int? get totalBytes => _totalBytes(headers);
  static int? _totalBytes(Map<String, String> headers) {
    final range = headers[HttpHeaders.contentRangeHeader];
    return (range == null
            ? null
            : int.tryParse(range.substring(range.lastIndexOf('/') + 1))) ??
        int.tryParse(headers[HttpHeaders.contentLengthHeader] ?? '');
  }
}

/// Keep-alive pools for API traffic. Recoverable reads use a separate
/// generation so recovery leaves active uploads, media and writes alone.
class HttpTransport {
  HttpTransport({
    this.connectionTimeout = const Duration(seconds: 30),
    this.idleTimeout = const Duration(seconds: 12),
    HttpClient Function()? factory,
  }) : _factory = factory ?? HttpClient.new;

  final Duration connectionTimeout;
  final Duration idleTimeout;
  final HttpClient Function() _factory;
  HttpClient? _client;
  HttpClient? _readClient;
  Stopwatch? _lastReadSocketFailure;
  HttpClient get client => _client ??= _create();
  HttpClient _create() => _factory()
    ..connectionTimeout = connectionTimeout
    ..idleTimeout = idleTimeout;

  void refreshReadPool() {
    final old = _readClient;
    _readClient = null;
    _lastReadSocketFailure = null;
    old?.close(force: false);
  }

  void _readPoolFailure(HttpClient pool) {
    if (!identical(pool, _readClient)) return;
    final previous = _lastReadSocketFailure;
    if (previous != null && previous.elapsed <= const Duration(seconds: 20)) {
      refreshReadPool();
    } else {
      _lastReadSocketFailure = Stopwatch()..start();
    }
  }

  static final Queue<NetworkDiagnostic> _diagnostics =
      Queue<NetworkDiagnostic>();
  static List<NetworkDiagnostic> get diagnostics =>
      List.unmodifiable(_diagnostics);

  /// Appends one allowlisted diagnostic and keeps only the newest 100.
  ///
  /// Shared so a caller that classifies a failure after [send] returned (for
  /// example parsing a response `Content-Type`) records the same safe shape
  /// instead of growing a second mechanism.
  static void recordDiagnostic(NetworkDiagnostic diagnostic) {
    _diagnostics.add(diagnostic);
    while (_diagnostics.length > 100) {
      _diagnostics.removeFirst();
    }
  }

  /// Parses a response `Content-Type` without leaking `dart:io`'s raw
  /// [HttpException]: a malformed header is recorded once and reported as the
  /// stable upstream failure the rest of the client already understands.
  static ContentType parseContentType(
    Map<String, String> headers, {
    required String service,
    required Duration elapsed,
    int? status,
  }) {
    final String raw =
        headers[HttpHeaders.contentTypeHeader] ?? 'application/octet-stream';
    try {
      return ContentType.parse(raw);
    } catch (error) {
      if (error is! HttpException && error is! FormatException) {
        rethrow;
      }
      recordDiagnostic(
        NetworkDiagnostic(
          service,
          NetworkPhase.headers,
          NetworkErrorKind.http,
          error.runtimeType.toString(),
          elapsed,
          DateTime.now().toUtc(),
          status: status,
        ),
      );
      throw upstreamUnavailable;
    }
  }

  /// Explicitly opted-in GETs have up to one retry within one total deadline.
  Future<TransportResponse> send(
    String method,
    Uri url, {
    required String service,
    required Duration timeout,
    required int maxBytes,
    Map<String, String> headers = const {},
    List<int>? body,
    RequestCancellation? cancellation,
    void Function(int received, int? total)? onProgress,
    bool recoverable = false,
    bool retryRead = false,
  }) async {
    final retry = retryRead && method == 'GET' && body == null;
    final recover = retry || recoverable;
    final cancel = cancellation ?? (retry ? RequestCancellation.current : null);
    final budget = Stopwatch()..start();
    Future<TransportResponse> sendAttempt(Duration deadline) => _sendAttempt(
      method,
      url,
      service: service,
      timeout: deadline,
      maxBytes: maxBytes,
      headers: headers,
      body: body,
      cancellation: cancel,
      onProgress: onProgress,
      recoverable: recover,
    );
    if (!retry) return sendAttempt(timeout);
    final first = timeout * 0.6;
    try {
      final response = await sendAttempt(first);
      if (!const {502, 503, 504}.contains(response.status) ||
          budget.elapsed >= timeout ||
          (cancel?.isCancelled ?? false)) {
        return response;
      }
    } on AuthFailure catch (failure) {
      if ((failure.code != upstreamTimeout.code &&
              failure.code != upstreamUnavailable.code) ||
          budget.elapsed >= timeout ||
          (cancel?.isCancelled ?? false)) {
        rethrow;
      }
    }
    return sendAttempt(timeout - budget.elapsed);
  }

  /// One deadline covers opening, upload, headers and the whole response body.
  Future<TransportResponse> _sendAttempt(
    String method,
    Uri url, {
    required String service,
    required Duration timeout,
    required int maxBytes,
    required Map<String, String> headers,
    List<int>? body,
    RequestCancellation? cancellation,
    void Function(int received, int? total)? onProgress,
    required bool recoverable,
  }) async {
    final clock = Stopwatch()..start();
    var phase = NetworkPhase.opening;
    HttpClient? pool;
    HttpClientRequest? request;
    int? receivedStatus;
    StreamSubscription<List<int>>? subscription;
    final result = Completer<TransportResponse>();
    bool ended = false;
    void record(NetworkErrorKind kind, String type, {int? status}) {
      recordDiagnostic(
        NetworkDiagnostic(
          service,
          phase,
          kind,
          type,
          clock.elapsed,
          DateTime.now().toUtc(),
          status: status,
        ),
      );
    }

    void fail(Object error, {NetworkErrorKind? kind}) {
      if (ended) return;
      ended = true;
      final classification =
          kind ??
          (error is TlsException
              ? NetworkErrorKind.tls
              : error is SocketException
              ? NetworkErrorKind.socket
              : error is HttpException
              ? NetworkErrorKind.http
              : NetworkErrorKind.response);
      record(
        classification,
        error.runtimeType.toString(),
        status: receivedStatus,
      );
      if (recoverable &&
          pool != null &&
          (classification == NetworkErrorKind.socket ||
              (classification == NetworkErrorKind.deadline &&
                  phase == NetworkPhase.opening))) {
        _readPoolFailure(pool!);
      }
      request?.abort();
      unawaited(subscription?.cancel());
      result.completeError(
        kind == NetworkErrorKind.deadline
            ? upstreamTimeout
            : error is AuthFailure
            ? error
            : upstreamUnavailable,
      );
    }

    final timer = Timer(
      timeout,
      () => fail(TimeoutException('deadline'), kind: NetworkErrorKind.deadline),
    );
    // Detach on completion so long-lived tokens do not retain old requests.
    void cancelRequest() =>
        fail(StateError('cancelled'), kind: NetworkErrorKind.cancelled);
    cancellation?._listeners.add(cancelRequest);
    if (cancellation?.isCancelled ?? false) {
      fail(StateError('cancelled'), kind: NetworkErrorKind.cancelled);
    }
    Future<void> run() async {
      try {
        if (ended) return;
        final selected = recoverable ? (_readClient ??= _create()) : client;
        pool = selected;
        final opened = await selected.openUrl(method, url);
        request = opened;
        if (ended) {
          opened.abort();
          return;
        }
        // Never follow a redirect with credentials or replay a write.
        opened.followRedirects = false;
        headers.forEach(opened.headers.set);
        phase = NetworkPhase.sending;
        if (body != null) {
          opened.contentLength = body.length;
          opened.add(body);
          await opened.flush();
          if (ended) return;
        }
        phase = NetworkPhase.headers;
        final response = await opened.close();
        if (ended) {
          await response.listen((_) {}).cancel();
          return;
        }
        phase = NetworkPhase.body;
        receivedStatus = response.statusCode;
        final responseHeaders = <String, String>{};
        response.headers.forEach((name, values) {
          if (values.isNotEmpty) {
            responseHeaders[name.toLowerCase()] = values.first;
          }
        });
        final total = TransportResponse._totalBytes(responseHeaders);
        final bytes = BytesBuilder(copy: false);
        subscription = response.listen(
          (chunk) {
            if (ended) return;
            bytes.add(chunk);
            if (bytes.length > maxBytes) {
              fail(upstreamMalformed);
              return;
            }
            try {
              onProgress?.call(bytes.length, total);
            } catch (error) {
              fail(error);
            }
          },
          onError: (Object error) => fail(error),
          onDone: () {
            if (ended) return;
            ended = true;
            // A redirect is never followed with credentials, so the business
            // layer rejects it; keep that rejected status queryable. 304 is the
            // legitimate conditional-avatar answer, not a rejection.
            if (response.statusCode >= 300 &&
                response.statusCode != HttpStatus.notModified) {
              record(
                NetworkErrorKind.response,
                'HttpStatus',
                status: response.statusCode,
              );
            } else if (recoverable) {
              record(
                NetworkErrorKind.success,
                'HttpStatus',
                status: response.statusCode,
              );
              if (identical(pool, _readClient)) _lastReadSocketFailure = null;
            }
            result.complete(
              TransportResponse(
                response.statusCode,
                bytes.takeBytes(),
                responseHeaders,
                elapsed: clock.elapsed,
              ),
            );
          },
        );
      } catch (error) {
        fail(error);
      }
    }

    unawaited(run());
    try {
      return await result.future;
    } finally {
      timer.cancel();
      cancellation?._listeners.remove(cancelRequest);
      clock.stop();
    }
  }
}
