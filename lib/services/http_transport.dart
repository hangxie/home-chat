import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../core/constants.dart';

/// Cooperative cancellation token shared across a turn's STT, LLM, and TTS calls.
class CancelToken {
  bool _cancelled = false;
  final List<void Function()> _listeners = [];

  bool get isCancelled => _cancelled;

  void addListener(void Function() listener) {
    if (_cancelled) {
      listener();
      return;
    }
    _listeners.add(listener);
  }

  void removeListener(void Function() listener) {
    _listeners.remove(listener);
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final copy = List<void Function()>.of(_listeners);
    _listeners.clear();
    for (final listener in copy) {
      try {
        listener();
      } catch (_) {
        // Ignore cleanup errors on already-closed sockets.
      }
    }
  }

  void throwIfCancelled() {
    if (_cancelled) throw const CancelledException();
  }
}

/// Thrown when an in-flight backend call is aborted by barge-in or user reset.
class CancelledException implements Exception {
  const CancelledException();

  @override
  String toString() => 'Turn cancelled';
}

/// Non-2xx or protocol error from STT, LLM, or TTS.
class BackendException implements Exception {
  const BackendException(this.service, this.statusCode, this.message);

  final String service;
  final int statusCode;
  final String message;

  @override
  String toString() => '$service returned $statusCode: $message';
}

/// Persistent HTTP/HTTPS transport with keep-alive pooling and instant request abort.
class HttpTransport {
  HttpTransport({HttpClient? client})
    : _client = client ?? _createDefaultClient();

  final HttpClient _client;

  static HttpClient _createDefaultClient() {
    final client = HttpClient()
      ..connectionTimeout = AppConstants.connectTimeout
      ..idleTimeout = const Duration(seconds: 60)
      ..maxConnectionsPerHost = 8;
    return client;
  }

  /// Perform a GET request and decode its JSON body.
  Future<dynamic> getJson(
    String service,
    Uri uri, {
    String token = '',
    CancelToken? cancelToken,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    cancelToken?.throwIfCancelled();
    final request = await _client.getUrl(uri).timeout(timeout);
    request.followRedirects = false;
    _applyHeaders(request, token: token);

    void onCancel() => request.abort(const CancelledException());
    cancelToken?.addListener(onCancel);

    try {
      final response = await request.close().timeout(timeout);
      final body = await utf8.decoder.bind(response).join().timeout(timeout);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw BackendException(
          service,
          response.statusCode,
          _describeHttpError(response, body),
        );
      }
      try {
        return jsonDecode(body);
      } on FormatException {
        throw BackendException(
          service,
          response.statusCode,
          'unexpected non-JSON response (check URL and Bearer token)',
        );
      }
    } on CancelledException {
      rethrow;
    } on HttpException catch (e) {
      if (cancelToken?.isCancelled ?? false) throw const CancelledException();
      throw BackendException(service, 0, e.message);
    } on SocketException catch (e) {
      if (cancelToken?.isCancelled ?? false) throw const CancelledException();
      throw BackendException(service, 0, e.message);
    } finally {
      cancelToken?.removeListener(onCancel);
    }
  }

  /// Perform a POST request and return the open [HttpClientResponse] once 2xx is verified.
  ///
  /// The caller must consume or cancel the response stream so keep-alive connections
  /// can be reused cleanly.
  Future<HttpClientResponse> postStream(
    String service,
    Uri uri, {
    required List<int> bodyBytes,
    required String contentType,
    String token = '',
    CancelToken? cancelToken,
    Duration timeout = AppConstants.backendTimeout,
  }) async {
    cancelToken?.throwIfCancelled();
    final request = await _client.postUrl(uri).timeout(timeout);
    request.followRedirects = false;
    _applyHeaders(request, token: token, contentType: contentType);
    request.contentLength = bodyBytes.length;

    void onCancel() => request.abort(const CancelledException());
    cancelToken?.addListener(onCancel);

    try {
      request.add(bodyBytes);
      final response = await request.close().timeout(timeout);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final detail = await _readErrorPreview(response);
        throw BackendException(
          service,
          response.statusCode,
          _describeHttpError(response, detail),
        );
      }
      return response;
    } on CancelledException {
      rethrow;
    } on HttpException catch (e) {
      if (cancelToken?.isCancelled ?? false) throw const CancelledException();
      throw BackendException(service, 0, e.message);
    } on SocketException catch (e) {
      if (cancelToken?.isCancelled ?? false) throw const CancelledException();
      throw BackendException(service, 0, e.message);
    } finally {
      cancelToken?.removeListener(onCancel);
    }
  }

  /// Sleep that terminates immediately if [cancelToken] fires.
  static Future<void> cancellableDelay(
    Duration duration,
    CancelToken cancelToken,
  ) {
    if (cancelToken.isCancelled) {
      return Future.error(const CancelledException());
    }
    final completer = Completer<void>();
    late final Timer timer;
    void onCancel() {
      timer.cancel();
      if (!completer.isCompleted) {
        completer.completeError(const CancelledException());
      }
    }

    timer = Timer(duration, () {
      cancelToken.removeListener(onCancel);
      if (!completer.isCompleted) completer.complete();
    });
    cancelToken.addListener(onCancel);
    return completer.future;
  }

  void close({bool force = false}) {
    _client.close(force: force);
  }

  void _applyHeaders(
    HttpClientRequest request, {
    String token = '',
    String? contentType,
  }) {
    if (contentType != null) {
      request.headers.set(HttpHeaders.contentTypeHeader, contentType);
    }
    if (token.trim().isNotEmpty) {
      request.headers.set(
        HttpHeaders.authorizationHeader,
        'Bearer ${token.trim()}',
      );
    }
  }

  Future<String> _readErrorPreview(HttpClientResponse response) async {
    final chunks = <int>[];
    await for (final chunk in response) {
      if (chunks.length < 2000) {
        final take = (2000 - chunks.length).clamp(0, chunk.length);
        chunks.addAll(chunk.sublist(0, take));
      }
    }
    return utf8.decode(chunks, allowMalformed: true);
  }

  static String _describeHttpError(HttpClientResponse response, String body) {
    final code = response.statusCode;
    if (code >= 300 && code < 400) {
      final location = response.headers.value(HttpHeaders.locationHeader);
      return location == null
          ? 'Redirected (check URL and Bearer token)'
          : 'Redirected to $location (check Bearer token)';
    }
    final detail = extractErrorDetail(body, code);
    if (code == 401 || code == 403) {
      return '$detail (check Bearer token in Settings)';
    }
    return detail;
  }

  static String extractErrorDetail(String raw, int statusCode) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return 'HTTP $statusCode';
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map<String, dynamic>) {
        final err = decoded['error'] ?? decoded['detail'];
        if (err is Map<String, dynamic> && err['message'] != null) {
          return err['message'].toString();
        }
        if (err is String && err.isNotEmpty) return err;
        if (err != null) return jsonEncode(err);
      }
    } catch (_) {
      // Not JSON; fall through to raw text.
    }
    return trimmed;
  }
}
