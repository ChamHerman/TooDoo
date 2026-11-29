import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../domain/byok_config.dart';
import '../domain/platform_contracts.dart';

/// Minimal HTTP response model used by AI/BYOK/proxy clients.
class AssistantHttpResponse {
  const AssistantHttpResponse({
    required this.statusCode,
    required this.headers,
    required this.body,
  });

  final int statusCode;
  final Map<String, String> headers;
  final String body;
}

/// Injectable JSON POST transport adapter for BYOK and proxy requests.
abstract interface class AssistantHttpClient {
  Future<AssistantHttpResponse> postJson({
    required Uri uri,
    required Map<String, String> headers,
    required Map<String, Object?> body,
    Duration timeout = const Duration(seconds: 20),
  });
}

/// Production `dart:io` HTTP client enforcing [EndpointUrlPolicy] before dialing sockets.
class DartIoAssistantHttpClient implements AssistantHttpClient {
  const DartIoAssistantHttpClient();

  @override
  Future<AssistantHttpResponse> postJson({
    required Uri uri,
    required Map<String, String> headers,
    required Map<String, Object?> body,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final assessment = EndpointUrlPolicy.evaluate(uri.toString());
    if (!assessment.allowed) {
      throw ArgumentError(assessment.reason ?? 'Disallowed endpoint URL');
    }

    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final request = await client.postUrl(uri).timeout(timeout);
      request.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
      headers.forEach((key, value) {
        request.headers.set(key, value);
      });
      request.add(utf8.encode(jsonEncode(body)));
      final response = await request.close().timeout(timeout);
      final responseBody = await utf8.decoder
          .bind(response)
          .join()
          .timeout(timeout);
      final responseHeaders = <String, String>{};
      response.headers.forEach((name, values) {
        if (values.isNotEmpty) {
          responseHeaders[name.toLowerCase()] = values.join(', ');
        }
      });
      return AssistantHttpResponse(
        statusCode: response.statusCode,
        headers: responseHeaders,
        body: responseBody,
      );
    } finally {
      client.close(force: true);
    }
  }
}

/// Diagnostic outcome of a single-token BYOK `Test Connection` probe.
class ByokProbeResult {
  const ByokProbeResult({required this.ok, required this.message});

  final bool ok;
  final String message;
}

/// Executes minimal 1-token `/chat/completions` connection probes with secret sanitization.
abstract final class ByokConnectionProbe {
  static Future<ByokProbeResult> run({
    required ByokConfig config,
    required ByokCredentials credentials,
    required PlatformBridge platformBridge,
    required AssistantHttpClient httpClient,
  }) async {
    final baseUrl = config.baseUrl.trim();
    final model = config.model.trim();
    final dartPolicy = EndpointUrlPolicy.evaluate(baseUrl);
    if (!dartPolicy.allowed) {
      return ByokProbeResult(
        ok: false,
        message: dartPolicy.reason ?? 'Invalid endpoint URL.',
      );
    }
    if (!await platformBridge.isEndpointUrlAllowed(baseUrl)) {
      return const ByokProbeResult(
        ok: false,
        message: 'Native Android URL policy blocked this endpoint.',
      );
    }
    if (model.isEmpty) {
      return const ByokProbeResult(
        ok: false,
        message: 'Enter a model identifier before testing the connection.',
      );
    }
    if (!dartPolicy.isCleartextLan && !credentials.hasApiKey) {
      return const ByokProbeResult(
        ok: false,
        message: 'Enter a BYOK API key for remote HTTPS providers.',
      );
    }

    final uri = EndpointUrlPolicy.buildChatCompletionsUri(baseUrl);
    final headers = <String, String>{
      'Accept': 'application/json',
      ...credentials.customHeaders,
    };
    if (credentials.hasApiKey) {
      headers['Authorization'] = 'Bearer ${credentials.apiKey.trim()}';
    }

    try {
      final response = await httpClient.postJson(
        uri: uri,
        headers: headers,
        body: {
          'model': model,
          'messages': [
            {'role': 'user', 'content': 'ping'},
          ],
          'max_tokens': 1,
          'temperature': 0,
        },
      );
      if (response.statusCode >= 200 && response.statusCode < 300) {
        final lanSuffix = dartPolicy.isCleartextLan ? ' (Unencrypted LAN)' : '';
        return ByokProbeResult(
          ok: true,
          message: 'Connection OK (HTTP ${response.statusCode})$lanSuffix.',
        );
      }
      if (response.statusCode == 401 || response.statusCode == 403) {
        return ByokProbeResult(
          ok: false,
          message:
              'Authentication rejected (HTTP ${response.statusCode}). Verify your BYOK credentials.',
        );
      }
      final cleaned = sanitizeSecretText(
        response.body.trim(),
        credentials: credentials,
      );
      final snippet = cleaned.length > 140
          ? '${cleaned.substring(0, 140)}...'
          : cleaned;
      return ByokProbeResult(
        ok: false,
        message: snippet.isEmpty
            ? 'Provider returned HTTP ${response.statusCode}.'
            : 'Provider returned HTTP ${response.statusCode}: $snippet',
      );
    } on TimeoutException {
      return const ByokProbeResult(
        ok: false,
        message: 'Connection probe timed out. Check endpoint reachability.',
      );
    } on Object catch (err) {
      final cleaned = sanitizeSecretText(
        err.toString(),
        credentials: credentials,
      );
      return ByokProbeResult(ok: false, message: 'Connection failed: $cleaned');
    }
  }
}
