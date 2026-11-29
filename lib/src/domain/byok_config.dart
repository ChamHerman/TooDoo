import 'reminder.dart';

/// Built-in provider presets for OpenAI-compatible BYOK AI configuration.
enum ByokPreset {
  openAi(
    storageKey: 'openai',
    label: 'OpenAI',
    defaultBaseUrl: 'https://api.openai.com/v1',
    defaultModel: 'gpt-4o-mini',
  ),
  gemini(
    storageKey: 'gemini',
    label: 'Gemini',
    defaultBaseUrl: 'https://generativelanguage.googleapis.com/v1beta/openai',
    defaultModel: 'gemini-2.5-flash',
  ),
  anthropic(
    storageKey: 'anthropic',
    label: 'Anthropic',
    defaultBaseUrl: 'https://api.anthropic.com/v1',
    defaultModel: 'claude-sonnet-4-20250514',
  ),
  openRouter(
    storageKey: 'openrouter',
    label: 'OpenRouter',
    defaultBaseUrl: 'https://openrouter.ai/api/v1',
    defaultModel: 'openai/gpt-4o-mini',
  ),
  localOllama(
    storageKey: 'local_ollama',
    label: 'Local Ollama / LAN',
    defaultBaseUrl: 'http://localhost:11434/v1',
    defaultModel: 'llama3.2',
  ),
  custom(
    storageKey: 'custom',
    label: 'Custom',
    defaultBaseUrl: '',
    defaultModel: '',
  );

  const ByokPreset({
    required this.storageKey,
    required this.label,
    required this.defaultBaseUrl,
    required this.defaultModel,
  });

  final String storageKey;
  final String label;
  final String defaultBaseUrl;
  final String defaultModel;

  static ByokPreset fromStorageKey(String raw) =>
      enumByStorageKey(values, (v) => v.storageKey, raw, 'ByokPreset');
}

/// URL transport security assessment returned by [EndpointUrlPolicy].
class EndpointUrlAssessment {
  const EndpointUrlAssessment({
    required this.allowed,
    required this.isCleartextLan,
    this.reason,
  });

  final bool allowed;
  final bool isCleartextLan;
  final String? reason;
}

/// Validates AI endpoint URLs without triggering DNS lookups.
///
/// Permits HTTPS anywhere, rejects cleartext HTTP for public hosts, and allows
/// HTTP strictly for loopback and RFC1918 private LAN addresses (flagged as
/// [EndpointUrlAssessment.isCleartextLan]).
abstract final class EndpointUrlPolicy {
  static final RegExp _digitsOnly = RegExp(r'^\d+$');

  static EndpointUrlAssessment evaluate(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) {
      return const EndpointUrlAssessment(
        allowed: false,
        isCleartextLan: false,
        reason: 'Enter an endpoint base URL.',
      );
    }

    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      return const EndpointUrlAssessment(
        allowed: false,
        isCleartextLan: false,
        reason: 'Enter a valid URL starting with https:// (or local http://).',
      );
    }
    if (uri.userInfo.isNotEmpty) {
      return const EndpointUrlAssessment(
        allowed: false,
        isCleartextLan: false,
        reason: 'Embedded credentials in URLs are not allowed.',
      );
    }
    if (uri.hasPort && (uri.port < 1 || uri.port > 65535)) {
      return const EndpointUrlAssessment(
        allowed: false,
        isCleartextLan: false,
        reason: 'Endpoint port must be between 1 and 65535.',
      );
    }

    final scheme = uri.scheme.toLowerCase();
    if (scheme == 'https') {
      return const EndpointUrlAssessment(allowed: true, isCleartextLan: false);
    }
    if (scheme != 'http') {
      return const EndpointUrlAssessment(
        allowed: false,
        isCleartextLan: false,
        reason:
            'Only https:// remote or local http:// LAN endpoints are allowed.',
      );
    }

    if (isLoopbackOrRfc1918Host(uri.host)) {
      return const EndpointUrlAssessment(allowed: true, isCleartextLan: true);
    }
    return const EndpointUrlAssessment(
      allowed: false,
      isCleartextLan: false,
      reason: 'Cleartext http:// is blocked for public hosts. Use https:// or a loopback / RFC1918 LAN address.',
    );
  }

  /// Resolves an OpenAI-compatible `/chat/completions` URI while preserving query params.
  static Uri buildChatCompletionsUri(String baseUrl) {
    final uri = Uri.parse(baseUrl.trim());
    final cleanPath = uri.path.replaceFirst(RegExp(r'/+$'), '');
    final nextPath = cleanPath.endsWith('/chat/completions')
        ? cleanPath
        : '$cleanPath/chat/completions';
    return uri.replace(path: nextPath);
  }

  static bool isLoopbackOrRfc1918Host(String rawHost) {
    final host = _normalizeHost(rawHost);
    if (host.isEmpty) {
      return false;
    }
    if (host == 'localhost') {
      return true;
    }
    if (_isLoopbackOrRfc1918Ipv4(host)) {
      return true;
    }
    return _isLoopbackOrPrivateMappedIpv6(host);
  }

  static String _normalizeHost(String rawHost) {
    var host = rawHost.trim();
    if (host.startsWith('[') && host.endsWith(']') && host.length > 2) {
      host = host.substring(1, host.length - 1);
    }
    final zoneIdx = host.indexOf('%');
    if (zoneIdx >= 0) {
      host = host.substring(0, zoneIdx);
    }
    return host.toLowerCase();
  }

  static bool _isLoopbackOrRfc1918Ipv4(String host) {
    final parts = host.split('.');
    if (parts.length != 4) {
      return false;
    }
    final octets = <int>[];
    for (final part in parts) {
      // Match TooDooNetworkSecurity.kt: reject leading zeroes / octal notation.
      if (!_digitsOnly.hasMatch(part) ||
          (part.length > 1 && part.startsWith('0'))) {
        return false;
      }
      final parsed = int.tryParse(part);
      if (parsed == null || parsed < 0 || parsed > 255) {
        return false;
      }
      octets.add(parsed);
    }
    final a = octets[0];
    final b = octets[1];
    return a == 127 ||
        a == 10 ||
        (a == 172 && b >= 16 && b <= 31) ||
        (a == 192 && b == 168);
  }

  static bool _isLoopbackOrPrivateMappedIpv6(String host) {
    if (!host.contains(':')) {
      return false;
    }
    final lastColon = host.lastIndexOf(':');
    final tail = host.substring(lastColon + 1);
    if (tail.contains('.')) {
      final prefix = host.substring(0, lastColon).toLowerCase();
      if (prefix == '::ffff' || prefix == '0:0:0:0:0:ffff' || prefix == '::') {
        return _isLoopbackOrRfc1918Ipv4(tail);
      }
      return false;
    }
    if (host.contains(':::')) {
      return false;
    }
    final halves = host.split('::');
    if (halves.length > 2) {
      return false;
    }
    final left = halves[0].isEmpty ? const <String>[] : halves[0].split(':');
    final right = halves.length == 2 && halves[1].isNotEmpty
        ? halves[1].split(':')
        : const <String>[];
    if (halves.length == 1 && left.length != 8) {
      return false;
    }
    final missing = 8 - (left.length + right.length);
    if (halves.length == 2 && missing < 1) {
      return false;
    }
    final expanded = <int>[];
    for (final group in left) {
      final value = _parseHexGroup(group);
      if (value == null) return false;
      expanded.add(value);
    }
    for (var i = 0; i < (halves.length == 2 ? missing : 0); i++) {
      expanded.add(0);
    }
    for (final group in right) {
      final value = _parseHexGroup(group);
      if (value == null) return false;
      expanded.add(value);
    }
    if (expanded.length != 8) {
      return false;
    }
    for (var i = 0; i < 7; i++) {
      if (expanded[i] != 0) return false;
    }
    return expanded[7] == 1;
  }

  static int? _parseHexGroup(String group) {
    if (group.isEmpty || group.length > 4) {
      return null;
    }
    return int.tryParse(group, radix: 16);
  }
}

/// Non-secret BYOK AI provider metadata stored in local SQLite & JSON backups.
class ByokConfig {
  const ByokConfig({
    this.preset = ByokPreset.custom,
    this.baseUrl = '',
    this.model = '',
  });

  final ByokPreset preset;
  final String baseUrl;
  final String model;

  bool get isConfigured => baseUrl.trim().isNotEmpty && model.trim().isNotEmpty;

  bool get hasAnyValue =>
      baseUrl.trim().isNotEmpty ||
      model.trim().isNotEmpty ||
      preset != ByokPreset.custom;

  ByokConfig copyWith({ByokPreset? preset, String? baseUrl, String? model}) {
    return ByokConfig(
      preset: preset ?? this.preset,
      baseUrl: baseUrl ?? this.baseUrl,
      model: model ?? this.model,
    );
  }

  Map<String, Object?> toSqlMap() => {
    'id': 1,
    'preset': preset.storageKey,
    'base_url': baseUrl.trim(),
    'model': model.trim(),
  };

  factory ByokConfig.fromSqlMap(Map<String, Object?> map) => ByokConfig(
    preset: ByokPreset.fromStorageKey(map['preset']! as String),
    baseUrl: (map['base_url'] as String? ?? '').trim(),
    model: (map['model'] as String? ?? '').trim(),
  );

  Map<String, Object?> toJsonMap() => {
    'preset': preset.storageKey,
    'baseUrl': baseUrl.trim(),
    'model': model.trim(),
  };

  factory ByokConfig.fromJsonMap(Map<String, Object?> map) {
    final presetRaw = map['preset'] as String?;
    final baseUrlRaw = map['baseUrl'] as String? ?? '';
    final modelRaw = map['model'] as String? ?? '';
    return ByokConfig(
      preset: presetRaw == null
          ? ByokPreset.custom
          : ByokPreset.fromStorageKey(presetRaw),
      baseUrl: baseUrlRaw.trim(),
      model: modelRaw.trim(),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is ByokConfig &&
      other.preset == preset &&
      other.baseUrl == baseUrl &&
      other.model == model;

  @override
  int get hashCode => Object.hash(preset, baseUrl, model);
}

/// Sensitive BYOK credentials persisted strictly inside [SecureStorage].
class ByokCredentials {
  const ByokCredentials({this.apiKey = '', this.customHeaders = const {}});

  static const String secureApiKeyKey = 'byok_api_key';
  static const String secureCustomHeadersKey = 'byok_custom_headers';

  static final RegExp _headerNamePattern = RegExp(
    r"^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$",
  );
  static final RegExp _controlCharsPattern = RegExp(r'[\x00-\x1F\x7F]');
  static const Set<String> reservedHeaderNames = {
    'host',
    'content-length',
    'transfer-encoding',
    'connection',
    'content-type',
    'authorization',
  };

  final String apiKey;
  final Map<String, String> customHeaders;

  bool get hasApiKey => apiKey.trim().isNotEmpty;

  /// Returns `true` when [raw] contains control characters such as CR/LF/NUL.
  static bool containsControlChars(String raw) =>
      _controlCharsPattern.hasMatch(raw);

  /// Validates [name] and [value] for safe HTTP transmission without CRLF injection.
  static void validateHeaderEntry(String name, String value) {
    if (name.isEmpty ||
        !_headerNamePattern.hasMatch(name) ||
        containsControlChars(name)) {
      throw ArgumentError(
        'Custom header name contains unsupported characters.',
      );
    }
    if (reservedHeaderNames.contains(name.toLowerCase())) {
      throw ArgumentError(
        'Header "${name.toLowerCase()}" is reserved and cannot be overridden.',
      );
    }
    if (value.isEmpty || containsControlChars(value)) {
      throw ArgumentError(
        'Custom header value cannot contain control characters.',
      );
    }
  }

  /// Validates the entire credential set before network submission or persistence.
  void validate() {
    final trimmedKey = apiKey.trim();
    if (containsControlChars(trimmedKey)) {
      throw ArgumentError('API key cannot contain control characters.');
    }
    for (final entry in customHeaders.entries) {
      validateHeaderEntry(entry.key.trim(), entry.value.trim());
    }
  }

  /// Builds outgoing HTTP headers merging custom headers cleanly with Accept and Authorization.
  Map<String, String> buildHttpHeaders() {
    final headers = <String, String>{};
    var hasAcceptHeader = false;
    for (final entry in customHeaders.entries) {
      if (entry.key.toLowerCase() == 'accept') {
        hasAcceptHeader = true;
      }
      headers[entry.key] = entry.value;
    }
    if (!hasAcceptHeader) {
      headers['Accept'] = 'application/json';
    }
    if (hasApiKey) {
      headers['Authorization'] = 'Bearer ${apiKey.trim()}';
    }
    return headers;
  }

  /// Parses `Header-Name: Value` lines into a validated header map without echoing raw input.
  static Map<String, String> parseCustomHeadersText(String raw) {
    final parsed = <String, String>{};
    final lines = raw.split('\n');
    for (var i = 0; i < lines.length; i++) {
      final rawLine = lines[i];
      if (rawLine.contains('\r')) {
        throw ArgumentError(
          'Line ${i + 1} in custom headers contains unsupported control characters.',
        );
      }
      final trimmed = rawLine.trim();
      if (trimmed.isEmpty) {
        continue;
      }
      final idx = trimmed.indexOf(':');
      if (idx <= 0) {
        throw ArgumentError(
          'Line ${i + 1} in custom headers must use "Header-Name: value".',
        );
      }
      final key = trimmed.substring(0, idx).trim();
      final value = trimmed.substring(idx + 1).trim();
      validateHeaderEntry(key, value);
      parsed[key] = value;
    }
    return Map.unmodifiable(parsed);
  }

  String formatCustomHeadersText() {
    if (customHeaders.isEmpty) {
      return '';
    }
    return customHeaders.entries.map((e) => '${e.key}: ${e.value}').join('\n');
  }

  @override
  bool operator ==(Object other) {
    if (other is! ByokCredentials ||
        other.apiKey != apiKey ||
        other.customHeaders.length != customHeaders.length) {
      return false;
    }
    for (final entry in customHeaders.entries) {
      if (other.customHeaders[entry.key] != entry.value) {
        return false;
      }
    }
    return true;
  }

  @override
  int get hashCode =>
      Object.hash(apiKey, Object.hashAll(customHeaders.entries));
}

/// Replaces any BYOK secret values from error or diagnostic text before display or logging.
String sanitizeSecretText(String raw, {required ByokCredentials credentials}) {
  var result = raw;
  final secrets =
      <String>[
          credentials.apiKey.trim(),
          ...credentials.customHeaders.values.map((v) => v.trim()),
        ].where((s) => s.length >= 3).toList()
        ..sort((a, b) => b.length.compareTo(a.length));
  for (final secret in secrets) {
    result = result.replaceAll(secret, '[REDACTED]');
  }
  return result;
}
