import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:http/http.dart' as http;

import '../config/app_config.dart';

class ApiException implements Exception {
  ApiException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => 'ApiException($statusCode): $message';
}

class ApiClient {
  ApiClient({http.Client? client}) : _client = client ?? http.Client();

  final http.Client _client;
  String? token;
  String? t1;
  String? sessionId;

  Future<dynamic> get(String path, [Map<String, Object?> query = const {}]) {
    return _sendWithRetry(
      () => _client.get(AppConfig.apiUri(path, query), headers: _headers),
    );
  }

  /// Idempotent GET without the generic retry loop.
  Future<dynamic> getOnce(
    String path,
    Map<String, Object?> query, {
    bool Function()? acceptSession,
    bool preserveEnvelope = false,
  }) => _sendWithRetry(
    () => _client.get(AppConfig.apiUri(path, query), headers: _headers),
    maxRetries: 0,
    allowRetry: false,
    acceptSession: acceptSession,
    preserveEnvelope: preserveEnvelope,
  );

  Future<dynamic> post(
    String path, {
    Map<String, Object?> query = const {},
    Map<String, Object?>? body,
    bool allowRetry = false,
    bool preserveEnvelope = false,
    bool updateSession = true,
    bool Function()? acceptSession,
  }) {
    return _sendWithRetry(
      () => _client.post(
        AppConfig.apiUri(path, query),
        headers: _headers,
        body: body == null ? null : jsonEncode(body),
      ),
      allowRetry: allowRetry,
      preserveEnvelope: preserveEnvelope,
      updateSession: updateSession,
      acceptSession: acceptSession,
    );
  }

  Map<String, String> get _headers {
    final headers = <String, String>{
      'Accept': 'application/json',
      'Content-Type': 'application/json',
    };

    if (token case final value?) {
      //headers['Authorization'] = 'Bearer $value';
      headers['X-Kg-Session-Id'] = value;
    }
    if (t1 case final value?) {
      headers['t1'] = value;
    }
    if (sessionId case final value?) {
      headers['X-Kg-Session-Id'] = value;
    }

    return headers;
  }

  /// 为幂等请求提供有限重试、单次超时和总体 deadline。
  Future<dynamic> _sendWithRetry(
    Future<http.Response> Function() request, {
    int maxRetries = 2,
    bool allowRetry = true,
    bool preserveEnvelope = false,
    bool updateSession = true,
    bool Function()? acceptSession,
  }) async {
    const attemptTimeout = Duration(seconds: 15);
    const overallTimeout = Duration(seconds: 45);
    final deadline = DateTime.now().add(overallTimeout);

    for (var attempt = 0; attempt <= maxRetries; attempt++) {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        throw TimeoutException('API request deadline exceeded');
      }
      try {
        final response = await request().timeout(
          remaining < attemptTimeout ? remaining : attemptTimeout,
        );
        final retryableStatus = const {
          500,
          502,
          503,
          504,
        }.contains(response.statusCode);
        if (allowRetry && retryableStatus && attempt < maxRetries) {
          await _waitBeforeRetry(response, attempt, deadline);
          continue;
        }
        return _processResponse(
          response,
          preserveEnvelope: preserveEnvelope,
          updateSession: updateSession && (acceptSession?.call() ?? true),
        );
      } on TimeoutException {
        if (!allowRetry || attempt >= maxRetries) rethrow;
        await _waitBeforeRetry(null, attempt, deadline);
      } on http.ClientException {
        if (!allowRetry || attempt >= maxRetries) rethrow;
        await _waitBeforeRetry(null, attempt, deadline);
      } on FormatException {
        rethrow;
      }
    }
    throw ApiException('请求失败，已重试 $maxRetries 次');
  }

  Future<void> _waitBeforeRetry(
    http.Response? response,
    int attempt,
    DateTime deadline,
  ) async {
    final retryAfter = int.tryParse(response?.headers['retry-after'] ?? '');
    final baseMs = retryAfter == null
        ? 500 * (1 << attempt)
        : (retryAfter * 1000).clamp(0, 15000);
    final jitterMs = math.Random().nextInt(250);
    final delay = Duration(milliseconds: baseMs + jitterMs);
    final remaining = deadline.difference(DateTime.now());
    if (remaining <= Duration.zero)
      throw TimeoutException('API request deadline exceeded');
    await Future.delayed(delay < remaining ? delay : remaining);
  }

  /// 处理响应：更新 sessionId、校验状态码、解码 JSON。
  /// 必须同步：调用点位于 `_sendWithRetry` 的 try 内，返回 Future 会让异常逃逸出重试范围。
  dynamic _processResponse(
    http.Response response, {
    required bool preserveEnvelope,
    required bool updateSession,
  }) {
    final responseSessionId = response.headers['x-kg-session-id'];
    if (updateSession &&
        responseSessionId != null &&
        responseSessionId.isNotEmpty) {
      sessionId = responseSessionId;
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw ApiException(response.body, statusCode: response.statusCode);
    }
    if (response.body.trim().isEmpty) {
      return null;
    }
    try {
      final decoded = jsonDecode(response.body);
      return preserveEnvelope ? decoded : unwrapData(decoded);
    } on FormatException {
      return response.body;
    }
  }

  void close() => _client.close();
}

dynamic unwrapData(dynamic json) {
  if (json is Map<String, dynamic>) {
    final data = json['data'];
    if (data != null) {
      return data;
    }
  }
  return json;
}
