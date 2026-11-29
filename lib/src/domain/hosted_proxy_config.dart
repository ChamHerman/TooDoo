import 'dart:convert';

import 'byok_config.dart';

/// Runtime feature-flagged Hosted Default Proxy configuration.
///
/// Defaults to disabled (`enabled: false`) in Phase 1 out-of-the-box builds so
/// offline Quick-Parser and optional user-supplied BYOK operate with zero
/// hosted server traffic.
class HostedProxyConfig {
  const HostedProxyConfig({
    this.enabled = false,
    this.endpointUrl = '',
    this.installToken = '',
  });

  final bool enabled;
  final String endpointUrl;
  final String installToken;

  bool get isUsable =>
      enabled &&
      EndpointUrlPolicy.evaluate(endpointUrl).allowed &&
      installToken.trim().isNotEmpty &&
      !ByokCredentials.containsControlChars(installToken.trim());
}

/// Attestation provider hook for Android Play Integrity tokens sent with
/// Hosted Proxy requests.
abstract interface class PlayIntegrityAttestationProvider {
  Future<String?> fetchAttestationToken({required String requestHash});
}

/// Default no-op attestation hook used when native Play Integrity is not active.
class NoopPlayIntegrityAttestationProvider
    implements PlayIntegrityAttestationProvider {
  const NoopPlayIntegrityAttestationProvider();

  @override
  Future<String?> fetchAttestationToken({required String requestHash}) async =>
      null;
}

/// Quota telemetry parsed from Hosted Proxy JSON bodies and response headers.
class ProxyQuotaStatus {
  const ProxyQuotaStatus({
    this.remaining,
    this.limit,
    this.resetAt,
    required this.isExhausted,
  });

  final int? remaining;
  final int? limit;
  final DateTime? resetAt;
  final bool isExhausted;

  bool get hasQuotaNumbers => remaining != null || limit != null;

  /// Parses `quota_remaining`, `quota_limit`, `reset_at`, `X-Quota-Remaining`,
  /// and `X-Quota-Limit` cleanly across body and HTTP headers.
  factory ProxyQuotaStatus.fromHttpResponse({
    required int statusCode,
    required Map<String, String> headers,
    Map<String, dynamic>? decodedBody,
  }) {
    final normalizedHeaders = <String, String>{
      for (final entry in headers.entries) entry.key.toLowerCase(): entry.value,
    };

    final remaining =
        _parseInt(decodedBody?['quota_remaining']) ??
        _parseInt(normalizedHeaders['x-quota-remaining']);
    final limit =
        _parseInt(decodedBody?['quota_limit']) ??
        _parseInt(normalizedHeaders['x-quota-limit']);
    final resetAt = _parseDateTime(decodedBody?['reset_at']);
    final exhausted =
        statusCode == 429 || (remaining != null && remaining <= 0);

    return ProxyQuotaStatus(
      remaining: remaining,
      limit: limit,
      resetAt: resetAt,
      isExhausted: exhausted,
    );
  }

  /// Human-readable status text rendered in the Assistant sheet.
  String describeLabel() {
    if (isExhausted) {
      if (remaining != null && limit != null) {
        return 'Hosted quota exhausted ($remaining/$limit)';
      }
      return 'Hosted quota exhausted';
    }
    if (remaining != null && limit != null) {
      return 'Hosted quota: $remaining/$limit remaining';
    }
    if (remaining != null) {
      return 'Hosted quota: $remaining remaining';
    }
    return 'Hosted proxy active';
  }

  static int? _parseInt(Object? raw) {
    if (raw is int) return raw;
    if (raw is num) return raw.round();
    if (raw is String) return int.tryParse(raw.trim());
    return null;
  }

  static DateTime? _parseDateTime(Object? raw) {
    if (raw is String && raw.trim().isNotEmpty) {
      return DateTime.tryParse(raw.trim())?.toLocal();
    }
    if (raw is int) {
      // Heuristic: < 1e11 indicates epoch seconds rather than milliseconds.
      final millis = raw < 100000000000 ? raw * 1000 : raw;
      return DateTime.fromMillisecondsSinceEpoch(millis, isUtc: true).toLocal();
    }
    return null;
  }
}

/// Computes a compact deterministic digest string of an outgoing canonical payload
/// to bind Play Integrity attestation tokens cleanly.
String computeProxyRequestDigest(String canonicalPayload) {
  final bytes = utf8.encode(canonicalPayload);
  var hashA = 0x811c9dc5;
  var hashB = 0x01000193;
  for (final byte in bytes) {
    hashA = ((hashA ^ byte) * 0x01000193) & 0xFFFFFFFF;
    hashB = ((hashB ^ (byte + 31)) * 0x85EBCA6B) & 0xFFFFFFFF;
  }
  return '${hashA.toRadixString(16).padLeft(8, '0')}'
      '${hashB.toRadixString(16).padLeft(8, '0')}';
}
