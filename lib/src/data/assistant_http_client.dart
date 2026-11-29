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

/// Production `dart:io` HTTP client enforcing [EndpointUrlPolicy], single-deadline
/// timeouts, non-redirecting sockets, and bounded UTF-8 response reads.
class DartIoAssistantHttpClient implements AssistantHttpClient {
  const DartIoAssistantHttpClient({this.maxResponseBytes = 1024 * 1024});

  final int maxResponseBytes;

  static const Set<String> _protectedTransportHeaders = {
    'host',
    'content-length',
    'transfer-encoding',
    'connection',
    'content-type',
  };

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

    for (final entry in headers.entries) {
      if (ByokCredentials.containsControlChars(entry.key) ||
          ByokCredentials.containsControlChars(entry.value)) {
        throw ArgumentError('HTTP header contains invalid control characters.');
      }
      if (_protectedTransportHeaders.contains(entry.key.toLowerCase())) {
        throw ArgumentError(
          'HTTP header "${entry.key.toLowerCase()}" cannot be overridden.',
        );
      }
    }

    final client = HttpClient()..connectionTimeout = timeout;
    try {
      return await _executeRequest(client, uri, headers, body).timeout(
        timeout,
        onTimeout: () =>
            throw TimeoutException('HTTP request timed out.', timeout),
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<AssistantHttpResponse> _executeRequest(
    HttpClient client,
    Uri uri,
    Map<String, String> headers,
    Map<String, Object?> body,
  ) async {
    final request = await client.postUrl(uri);
    // Block redirects so remote endpoints cannot downgrade HTTPS -> cleartext HTTP
    // or forward credentials to third-party or link-local hosts.
    request.followRedirects = false;
    request.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
    headers.forEach((key, value) {
      request.headers.set(key, value);
    });
    request.add(utf8.encode(jsonEncode(body)));
    final response = await request.close();

    final collected = <int>[];
    await for (final chunk in response) {
      final remaining = maxResponseBytes - collected.length;
      if (remaining <= 0) {
        break;
      }
      if (chunk.length <= remaining) {
        collected.addAll(chunk);
      } else {
        collected.addAll(chunk.take(remaining));
        break;
      }
    }

    final responseBody = utf8.decode(collected, allowMalformed: true);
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
    try {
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
      credentials.validate();

      final uri = EndpointUrlPolicy.buildChatCompletionsUri(baseUrl);
      final headers = <String, String>{};
      var hasAcceptHeader = false;
      for (final entry in credentials.customHeaders.entries) {
        if (entry.key.toLowerCase() == 'accept') {
          hasAcceptHeader = true;
        }
        headers[entry.key] = entry.value;
      }
      if (!hasAcceptHeader) {
        headers['Accept'] = 'application/json';
      }
      if (credentials.hasApiKey) {
        headers['Authorization'] = 'Bearer ${credentials.apiKey.trim()}';
      }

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
      if (response.statusCode >= 300 && response.statusCode < 400) {
        return ByokProbeResult(
          ok: false,
          message:
              'Endpoint returned HTTP ${response.statusCode} redirect, which is blocked for credential safety.',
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
