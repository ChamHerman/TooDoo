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

  /// Returns `true` when quota was reported exhausted and [now] has not yet
  /// passed [resetAt] (if provided).
  bool isCurrentlyExhausted(DateTime now) {
    if (!isExhausted) return false;
    final reset = resetAt;
    if (reset != null && !now.isBefore(reset)) {
      return false;
    }
    return true;
  }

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
    final resetSuffix = _formatResetSuffix();
    if (isExhausted) {
      if (remaining != null && limit != null) {
        return 'Hosted quota exhausted ($remaining/$limit)$resetSuffix';
      }
      return 'Hosted quota exhausted$resetSuffix';
    }
    if (remaining != null && limit != null) {
      return 'Hosted quota: $remaining/$limit remaining$resetSuffix';
    }
    if (remaining != null) {
      return 'Hosted quota: $remaining remaining$resetSuffix';
    }
    return 'Hosted proxy active$resetSuffix';
  }

  String _formatResetSuffix() {
    final reset = resetAt;
    if (reset == null) {
      return '';
    }
    String two(int value) => value.toString().padLeft(2, '0');
    return ' · Resets ${reset.year}-${two(reset.month)}-${two(reset.day)} '
        '${two(reset.hour)}:${two(reset.minute)}';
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

/// Computes lowercase hex SHA-256 digest of [canonicalPayload] using 32-bit
/// operations safe across native Dart VM and JS runtimes for Play Integrity binding.
String computeProxyRequestDigest(String canonicalPayload) {
  const k = <int>[
    0x428a2f98,
    0x71374491,
    0xb5c0fbcf,
    0xe9b5dba5,
    0x3956c25b,
    0x59f111f1,
    0x923f82a4,
    0xab1c5ed5,
    0xd807aa98,
    0x12835b01,
    0x243185be,
    0x550c7dc3,
    0x72be5d74,
    0x80deb1fe,
    0x9bdc06a7,
    0xc19bf174,
    0xe49b69c1,
    0xefbe4786,
    0x0fc19dc6,
    0x240ca1cc,
    0x2de92c6f,
    0x4a7484aa,
    0x5cb0a9dc,
    0x76f988da,
    0x983e5152,
    0xa831c66d,
    0xb00327c8,
    0xbf597fc7,
    0xc6e00bf3,
    0xd5a79147,
    0x06ca6351,
    0x14292967,
    0x27b70a85,
    0x2e1b2138,
    0x4d2c6dfc,
    0x53380d13,
    0x650a7354,
    0x766a0abb,
    0x81c2c92e,
    0x92722c85,
    0xa2bfe8a1,
    0xa81a664b,
    0xc24b8b70,
    0xc76c51a3,
    0xd192e819,
    0xd6990624,
    0xf40e3585,
    0x106aa070,
    0x19a4c116,
    0x1e376c08,
    0x2748774c,
    0x34b0bcb5,
    0x391c0cb3,
    0x4ed8aa4a,
    0x5b9cca4f,
    0x682e6ff3,
    0x748f82ee,
    0x78a5636f,
    0x84c87814,
    0x8cc70208,
    0x90befffa,
    0xa4506ceb,
    0xbef9a3f7,
    0xc67178f2,
  ];
  final h = <int>[
    0x6a09e667,
    0xbb67ae85,
    0x3c6ef372,
    0xa54ff53a,
    0x510e527f,
    0x9b05688c,
    0x1f83d9ab,
    0x5be0cd19,
  ];

  final input = utf8.encode(canonicalPayload);
  final bitLength = input.length * 8;
  final padded = <int>[...input, 0x80];
  while ((padded.length % 64) != 56) {
    padded.add(0);
  }
  for (var shift = 56; shift >= 0; shift -= 8) {
    padded.add((bitLength >> shift) & 0xFF);
  }

  int rotr(int x, int n) => ((x >>> n) | (x << (32 - n))) & 0xFFFFFFFF;

  final w = List<int>.filled(64, 0);
  for (var offset = 0; offset < padded.length; offset += 64) {
    for (var i = 0; i < 16; i++) {
      final base = offset + i * 4;
      w[i] =
          ((padded[base] << 24) |
              (padded[base + 1] << 16) |
              (padded[base + 2] << 8) |
              padded[base + 3]) &
          0xFFFFFFFF;
    }
    for (var i = 16; i < 64; i++) {
      final s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >>> 3);
      final s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >>> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xFFFFFFFF;
    }

    var a = h[0], b = h[1], c = h[2], d = h[3];
    var e = h[4], f = h[5], g = h[6], hh = h[7];

    for (var i = 0; i < 64; i++) {
      final s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
      final ch = (e & f) ^ ((~e) & g);
      final temp1 = (hh + s1 + ch + k[i] + w[i]) & 0xFFFFFFFF;
      final s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final temp2 = (s0 + maj) & 0xFFFFFFFF;

      hh = g;
      g = f;
      f = e;
      e = (d + temp1) & 0xFFFFFFFF;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) & 0xFFFFFFFF;
    }

    h[0] = (h[0] + a) & 0xFFFFFFFF;
    h[1] = (h[1] + b) & 0xFFFFFFFF;
    h[2] = (h[2] + c) & 0xFFFFFFFF;
    h[3] = (h[3] + d) & 0xFFFFFFFF;
    h[4] = (h[4] + e) & 0xFFFFFFFF;
    h[5] = (h[5] + f) & 0xFFFFFFFF;
    h[6] = (h[6] + g) & 0xFFFFFFFF;
    h[7] = (h[7] + hh) & 0xFFFFFFFF;
  }

  return h.map((word) => word.toRadixString(16).padLeft(8, '0')).join();
}
