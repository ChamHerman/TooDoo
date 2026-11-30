import 'dart:async';
import 'dart:convert';

import '../data/assistant_http_client.dart';
import '../domain/app_preferences.dart';
import '../domain/assistant_models.dart';
import '../domain/byok_config.dart';
import '../domain/hosted_proxy_config.dart';
import '../domain/platform_contracts.dart';
import '../domain/reminder.dart';
import '../domain/scoped_assistant.dart';

/// Privacy-preserving scoped LLM assistant orchestrator supporting direct BYOK
/// `/chat/completions`, runtime-flagged Hosted Default Proxy with Play Integrity
/// and quota parsing, bounded schema retry, and 2-turn clarification capping.
abstract final class ScopedAssistantService {
  static const Duration _attestationTimeout = Duration(seconds: 10);

  static Future<AssistantTurnOutcome> runTurn({
    required String prompt,
    required List<AssistantHistoryMessage> history,
    required int clarificationTurnsUsed,
    required ByokConfig byokConfig,
    required ByokCredentials byokCredentials,
    HostedProxyConfig hostedProxyConfig = const HostedProxyConfig(),
    ProxyQuotaStatus? currentHostedQuota,
    PlayIntegrityAttestationProvider playIntegrityProvider =
        const NoopPlayIntegrityAttestationProvider(),
    required List<Reminder> allReminders,
    required AppPreferences preferences,
    required Clock clock,
    required PlatformBridge platformBridge,
    required AssistantHttpClient httpClient,
  }) async {
    final trimmedPrompt = prompt.trim();
    if (trimmedPrompt.isEmpty) {
      return const AssistantTurnOutcome(
        errorMessage: 'Type or dictate a Reminder request first.',
      );
    }

    if (byokConfig.isConfigured) {
      return _runByokTurn(
        prompt: trimmedPrompt,
        history: history,
        clarificationTurnsUsed: clarificationTurnsUsed,
        byokConfig: byokConfig,
        byokCredentials: byokCredentials,
        allReminders: allReminders,
        preferences: preferences,
        clock: clock,
        platformBridge: platformBridge,
        httpClient: httpClient,
      );
    }

    if (hostedProxyConfig.enabled) {
      return _runHostedProxyTurn(
        prompt: trimmedPrompt,
        history: history,
        clarificationTurnsUsed: clarificationTurnsUsed,
        hostedProxyConfig: hostedProxyConfig,
        currentHostedQuota: currentHostedQuota,
        playIntegrityProvider: playIntegrityProvider,
        allReminders: allReminders,
        preferences: preferences,
        clock: clock,
        platformBridge: platformBridge,
        httpClient: httpClient,
      );
    }

    return const AssistantTurnOutcome(
      errorMessage: 'No AI backend enabled. Use offline shortcuts ("in 20m", "every 2h", "at 8pm", "tomorrow"), tap + to create manually, or configure BYOK in Settings.',
    );
  }

  static Future<AssistantTurnOutcome> _runByokTurn({
    required String prompt,
    required List<AssistantHistoryMessage> history,
    required int clarificationTurnsUsed,
    required ByokConfig byokConfig,
    required ByokCredentials byokCredentials,
    required List<Reminder> allReminders,
    required AppPreferences preferences,
    required Clock clock,
    required PlatformBridge platformBridge,
    required AssistantHttpClient httpClient,
  }) async {
    final urlAssessment = EndpointUrlPolicy.evaluate(byokConfig.baseUrl);
    if (!urlAssessment.allowed) {
      return AssistantTurnOutcome(
        errorMessage: urlAssessment.reason ?? 'Disallowed BYOK endpoint URL.',
      );
    }
    try {
      if (!await platformBridge.isEndpointUrlAllowed(byokConfig.baseUrl)) {
        return const AssistantTurnOutcome(
          errorMessage: 'Native Android URL policy blocked this endpoint.',
        );
      }
      if (!urlAssessment.isCleartextLan && !byokCredentials.hasApiKey) {
        return const AssistantTurnOutcome(
          errorMessage: 'Enter your BYOK API key in Settings before using AI.',
        );
      }
      byokCredentials.validate();
    } on ArgumentError catch (err) {
      return AssistantTurnOutcome(
        errorMessage: err.message?.toString() ?? 'Invalid BYOK credentials.',
      );
    } on Object catch (err) {
      return AssistantTurnOutcome(
        errorMessage: sanitizeSecretText(
          'Endpoint validation failed: $err',
          credentials: byokCredentials,
        ),
      );
    }

    final now = clock.now();
    final counts = _computeAggregateCounts(allReminders);
    final userContent = ScopedAssistantPrompt.encodeScopedUserMessage(
      prompt: prompt,
      history: history,
      now: now,
      timezone: clock.timeZoneId,
      dueCount: counts.due,
      scheduledCount: counts.scheduled,
      recurringCount: counts.recurring,
    );

    final uri = EndpointUrlPolicy.buildChatCompletionsUri(byokConfig.baseUrl);
    final headers = byokCredentials.buildHttpHeaders();
    final baseMessages = <Map<String, Object?>>[
      {'role': 'system', 'content': ScopedAssistantPrompt.systemPrompt},
      {'role': 'user', 'content': userContent},
    ];

    try {
      var usedRetry = false;
      ParsedLlmIntent parsed;
      String? lastRawContent;

      try {
        lastRawContent = await _dispatchChatCompletion(
          httpClient: httpClient,
          uri: uri,
          headers: headers,
          model: byokConfig.model,
          messages: baseMessages,
        );
        parsed = ScopedLlmResponseParser.parse(
          rawContent: lastRawContent,
          sourcePrompt: prompt,
          now: now,
          defaults: preferences,
        );
      } on FormatException {
        usedRetry = true;
        final retryMessages = <Map<String, Object?>>[
          ...baseMessages,
          if (lastRawContent != null && lastRawContent.trim().isNotEmpty)
            {'role': 'assistant', 'content': lastRawContent},
          {'role': 'user', 'content': ScopedAssistantPrompt.schemaRetryHint},
        ];
        final secondRaw = await _dispatchChatCompletion(
          httpClient: httpClient,
          uri: uri,
          headers: headers,
          model: byokConfig.model,
          messages: retryMessages,
        );
        parsed = ScopedLlmResponseParser.parse(
          rawContent: secondRaw,
          sourcePrompt: prompt,
          now: now,
          defaults: preferences,
        );
      }

      return _resolveLocally(
        parsed: parsed,
        prompt: prompt,
        clarificationTurnsUsed: clarificationTurnsUsed,
        allReminders: allReminders,
        preferences: preferences,
        now: now,
        usedRetry: usedRetry,
      );
    } on FormatException {
      return AssistantTurnOutcome(
        manualHandoffRequired: true,
        manualHandoffDraft: _buildFallbackDraft(prompt, preferences, now),
        usedSchemaRetry: true,
        errorMessage: 'Assistant returned unexpected formatting twice. Finish manually in Sheet or adjust your prompt.',
      );
    } on TimeoutException {
      return const AssistantTurnOutcome(
        errorMessage: 'AI request timed out. You can still use offline shortcuts or Edit in Sheet.',
      );
    } on Object catch (err) {
      return AssistantTurnOutcome(
        errorMessage: sanitizeSecretText(
          'AI request failed: $err',
          credentials: byokCredentials,
        ),
      );
    }
  }

  static Future<AssistantTurnOutcome> _runHostedProxyTurn({
    required String prompt,
    required List<AssistantHistoryMessage> history,
    required int clarificationTurnsUsed,
    required HostedProxyConfig hostedProxyConfig,
    required ProxyQuotaStatus? currentHostedQuota,
    required PlayIntegrityAttestationProvider playIntegrityProvider,
    required List<Reminder> allReminders,
    required AppPreferences preferences,
    required Clock clock,
    required PlatformBridge platformBridge,
    required AssistantHttpClient httpClient,
  }) async {
    final now = clock.now();
    if (currentHostedQuota != null &&
        currentHostedQuota.isCurrentlyExhausted(now)) {
      return AssistantTurnOutcome(
        quotaStatus: currentHostedQuota,
        errorMessage: _formatExhaustedFallbackMessage(currentHostedQuota),
      );
    }

    final endpoint = hostedProxyConfig.endpointUrl.trim();
    final installToken = hostedProxyConfig.installToken.trim();
    final urlAssessment = EndpointUrlPolicy.evaluate(endpoint);
    if (!urlAssessment.allowed) {
      return AssistantTurnOutcome(
        errorMessage: urlAssessment.reason ?? 'Hosted proxy URL is disallowed.',
      );
    }
    if (installToken.isEmpty ||
        ByokCredentials.containsControlChars(installToken)) {
      return const AssistantTurnOutcome(
        errorMessage: 'Hosted AI unavailable cleanly; use offline shortcuts ("in 20m", "every 2h"), + manual entry, or BYOK in Settings.',
      );
    }
    try {
      if (!await platformBridge.isEndpointUrlAllowed(endpoint)) {
        return const AssistantTurnOutcome(
          errorMessage: 'Native Android URL policy blocked the hosted proxy.',
        );
      }
    } on Object {
      return const AssistantTurnOutcome(
        errorMessage: 'Could not verify hosted proxy URL policy. Use offline shortcuts or BYOK in Settings.',
      );
    }

    final counts = _computeAggregateCounts(allReminders);
    final payloadBody = ScopedAssistantPrompt.buildScopedPayloadMap(
      prompt: prompt,
      history: history,
      now: now,
      timezone: clock.timeZoneId,
      dueCount: counts.due,
      scheduledCount: counts.scheduled,
      recurringCount: counts.recurring,
      installToken: installToken,
    );

    ProxyQuotaStatus? latestQuota;
    final observedAttestationTokens = <String, String>{};
    ByokCredentials currentRedactionCredentials() => ByokCredentials(
      apiKey: installToken,
      customHeaders: observedAttestationTokens,
    );

    Future<_HostedProxyAttemptResult> executeAttempt(
      Map<String, Object?> attemptBody,
    ) async {
      final digest = computeProxyRequestDigest(jsonEncode(attemptBody));
      final attestation = await playIntegrityProvider
          .fetchAttestationToken(requestHash: digest)
          .timeout(_attestationTimeout);
      if (attestation != null && attestation.trim().isNotEmpty) {
        observedAttestationTokens['attestation_${observedAttestationTokens.length}'] =
            attestation.trim();
      }
      final headers = <String, String>{
        'Accept': 'application/json',
        if (attestation != null &&
            attestation.trim().isNotEmpty &&
            !ByokCredentials.containsControlChars(attestation))
          'X-Play-Integrity-Token': attestation.trim(),
      };
      return _dispatchHostedProxyCall(
        httpClient: httpClient,
        uri: Uri.parse(endpoint),
        headers: headers,
        body: attemptBody,
        prompt: prompt,
        now: now,
        preferences: preferences,
        onQuotaParsed: (quota) => latestQuota = quota,
      );
    }

    try {
      var usedRetry = false;
      ParsedLlmIntent parsed;
      try {
        final first = await executeAttempt(payloadBody);
        if (first.quotaExhaustedMessage != null) {
          return AssistantTurnOutcome(
            quotaStatus: first.quota,
            errorMessage: first.quotaExhaustedMessage,
          );
        }
        parsed = first.parsed!;
      } on FormatException {
        if (latestQuota != null && latestQuota!.isExhausted) {
          return AssistantTurnOutcome(
            quotaStatus: latestQuota,
            errorMessage: _formatExhaustedFallbackMessage(latestQuota!),
          );
        }
        usedRetry = true;
        final retryPayload = <String, Object?>{
          ...payloadBody,
          'conversation_history': [
            ...(payloadBody['conversation_history']! as List<Object?>),
            {'role': 'user', 'content': ScopedAssistantPrompt.schemaRetryHint},
          ],
        };
        final second = await executeAttempt(retryPayload);
        if (second.quotaExhaustedMessage != null) {
          return AssistantTurnOutcome(
            quotaStatus: second.quota,
            errorMessage: second.quotaExhaustedMessage,
            usedSchemaRetry: true,
          );
        }
        parsed = second.parsed!;
      }

      return _resolveLocally(
        parsed: parsed,
        prompt: prompt,
        clarificationTurnsUsed: clarificationTurnsUsed,
        allReminders: allReminders,
        preferences: preferences,
        now: now,
        usedRetry: usedRetry,
        quotaStatus: latestQuota,
      );
    } on FormatException {
      return AssistantTurnOutcome(
        manualHandoffRequired: true,
        manualHandoffDraft: _buildFallbackDraft(prompt, preferences, now),
        usedSchemaRetry: true,
        quotaStatus: latestQuota,
        errorMessage: 'Hosted Assistant returned unexpected formatting twice. Finish manually in Sheet or configure BYOK in Settings.',
      );
    } on TimeoutException {
      return AssistantTurnOutcome(
        quotaStatus: latestQuota,
        errorMessage: 'Hosted Assistant timed out. Use offline shortcuts ("in 20m", "every 2h"), manual + entry, or BYOK in Settings.',
      );
    } on Object catch (err) {
      return AssistantTurnOutcome(
        quotaStatus: latestQuota,
        errorMessage: sanitizeSecretText(
          'Hosted Assistant failed ($err). Use offline shortcuts or configure BYOK in Settings.',
          credentials: currentRedactionCredentials(),
        ),
      );
    }
  }

  static Future<_HostedProxyAttemptResult> _dispatchHostedProxyCall({
    required AssistantHttpClient httpClient,
    required Uri uri,
    required Map<String, String> headers,
    required Map<String, Object?> body,
    required String prompt,
    required DateTime now,
    required AppPreferences preferences,
    required void Function(ProxyQuotaStatus) onQuotaParsed,
  }) async {
    final response = await httpClient.postJson(
      uri: uri,
      headers: headers,
      body: body,
    );
    Map<String, dynamic>? decodedMap;
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is Map<String, dynamic>) {
        decodedMap = decoded;
      }
    } on FormatException {
      decodedMap = null;
    }

    final quota = ProxyQuotaStatus.fromHttpResponse(
      statusCode: response.statusCode,
      headers: response.headers,
      decodedBody: decodedMap,
    );
    onQuotaParsed(quota);

    if (response.statusCode == 429) {
      return _HostedProxyAttemptResult(
        quota: quota,
        quotaExhaustedMessage: _formatExhaustedFallbackMessage(quota),
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw StateError('HTTP ${response.statusCode}');
    }
    if (decodedMap == null) {
      throw const FormatException('Invalid proxy JSON body');
    }

    final rawContent = _tryExtractProxyIntentJson(decodedMap);
    if (rawContent == null) {
      if (quota.isExhausted) {
        return _HostedProxyAttemptResult(
          quota: quota,
          quotaExhaustedMessage: _formatExhaustedFallbackMessage(quota),
        );
      }
      throw const FormatException(
        'Missing intent or choices in proxy response',
      );
    }

    final parsed = ScopedLlmResponseParser.parse(
      rawContent: rawContent,
      sourcePrompt: prompt,
      now: now,
      defaults: preferences,
    );
    return _HostedProxyAttemptResult(parsed: parsed, quota: quota);
  }

  static String? _tryExtractProxyIntentJson(Map<String, dynamic> decodedMap) {
    final intent = decodedMap['intent'];
    if (intent is Map<String, dynamic>) {
      return jsonEncode(intent);
    }
    if (intent is String && intent.trim().isNotEmpty) {
      return intent;
    }
    if (decodedMap.containsKey('action')) {
      return jsonEncode(decodedMap);
    }
    final choices = decodedMap['choices'];
    if (choices is List && choices.isNotEmpty) {
      final first = choices.first;
      if (first is Map<String, dynamic>) {
        final msg = first['message'];
        if (msg is Map<String, dynamic>) {
          final content = msg['content'];
          if (content is String && content.trim().isNotEmpty) {
            return content;
          }
        }
      }
    }
    return null;
  }

  static String _formatExhaustedFallbackMessage(ProxyQuotaStatus quota) {
    return '${quota.describeLabel()}. Use offline Quick-Parser shortcuts ("in 20m", "every 2h"), manual + entry, or configure BYOK in Settings.';
  }

  static AssistantTurnOutcome _resolveLocally({
    required ParsedLlmIntent parsed,
    required String prompt,
    required int clarificationTurnsUsed,
    required List<Reminder> allReminders,
    required AppPreferences preferences,
    required DateTime now,
    required bool usedRetry,
    ProxyQuotaStatus? quotaStatus,
  }) {
    switch (parsed.type) {
      case AssistantIntentType.createReminder:
        return AssistantTurnOutcome(
          pendingAction: AssistantPendingAction.createDraft(
            parsed.createDraft!,
          ),
          usedSchemaRetry: usedRetry,
          quotaStatus: quotaStatus,
        );
      case AssistantIntentType.askClarification:
        if (clarificationTurnsUsed >=
            ScopedAssistantPrompt.maxClarificationTurns) {
          return AssistantTurnOutcome(
            manualHandoffRequired: true,
            manualHandoffDraft: _buildFallbackDraft(prompt, preferences, now),
            usedSchemaRetry: usedRetry,
            quotaStatus: quotaStatus,
            errorMessage:
                'Clarification limit reached (${ScopedAssistantPrompt.maxClarificationTurns} turns). Tap "Edit in Sheet" to complete manually.',
          );
        }
        return AssistantTurnOutcome(
          clarification: parsed.clarification,
          usedSchemaRetry: usedRetry,
          quotaStatus: quotaStatus,
        );
      case AssistantIntentType.queryReminders:
        final filter = parsed.filter ?? const LocalReminderFilter();
        final matches = filter.resolveMatches(
          allReminders,
          now,
          mutableOnly: false,
        );
        final summaryLabel = matches.isEmpty
            ? 'No matching Reminders found locally.'
            : 'Found ${matches.length} ${matches.length == 1 ? 'Reminder' : 'Reminders'} locally:';
        return AssistantTurnOutcome(
          querySummary: AssistantQuerySummary(
            matches: matches,
            summaryLabel: summaryLabel,
          ),
          usedSchemaRetry: usedRetry,
          quotaStatus: quotaStatus,
        );
      case AssistantIntentType.updateReminder:
      case AssistantIntentType.snoozeReminder:
      case AssistantIntentType.completeReminder:
      case AssistantIntentType.archiveReminder:
      case AssistantIntentType.deleteReminder:
        final filter = parsed.filter ?? const LocalReminderFilter();
        final matches = filter.resolveMatches(
          allReminders,
          now,
          mutableOnly: true,
        );
        if (matches.isEmpty) {
          return AssistantTurnOutcome(
            usedSchemaRetry: usedRetry,
            quotaStatus: quotaStatus,
            errorMessage: 'No active Scheduled, Due, or Snoozed Reminders matched that command. Nothing was changed.',
          );
        }
        return AssistantTurnOutcome(
          pendingAction: AssistantPendingAction.fromTargetAction(
            type: parsed.type,
            targets: matches,
            snoozeDuration: parsed.snoozeMinutes != null
                ? Duration(minutes: parsed.snoozeMinutes!)
                : null,
            newTitle: parsed.newTitle,
            newTriggerAt: parsed.newTriggerAt,
            newCountdownOffset: parsed.newCountdownOffset,
            newAlertMode: parsed.newAlertMode,
            newSticky: parsed.newSticky,
            sourcePrompt: prompt,
          ),
          usedSchemaRetry: usedRetry,
          quotaStatus: quotaStatus,
        );
    }
  }

  static Future<String> _dispatchChatCompletion({
    required AssistantHttpClient httpClient,
    required Uri uri,
    required Map<String, String> headers,
    required String model,
    required List<Map<String, Object?>> messages,
  }) async {
    final response = await httpClient.postJson(
      uri: uri,
      headers: headers,
      body: {'model': model, 'messages': messages, 'temperature': 0},
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw StateError('Provider returned HTTP ${response.statusCode}.');
    }
    final decoded = jsonDecode(response.body);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Invalid completion envelope');
    }
    final choices = decoded['choices'];
    if (choices is! List || choices.isEmpty) {
      throw const FormatException('Missing choices in completion');
    }
    final first = choices.first;
    if (first is! Map<String, dynamic>) {
      throw const FormatException('Invalid choice object');
    }
    final message = first['message'];
    if (message is! Map<String, dynamic>) {
      throw const FormatException('Missing message in choice');
    }
    final content = message['content'];
    if (content is! String || content.trim().isEmpty) {
      throw const FormatException('Empty assistant content');
    }
    return content;
  }

  static ({int due, int scheduled, int recurring}) _computeAggregateCounts(
    List<Reminder> allReminders,
  ) {
    var due = 0;
    var scheduled = 0;
    var recurring = 0;
    for (final r in allReminders) {
      if (r.state == ReminderState.due) {
        due += 1;
      } else if (r.state == ReminderState.scheduled ||
          r.state == ReminderState.snoozed) {
        scheduled += 1;
      }
      if (r.kind == ReminderKind.recurring &&
          (r.state == ReminderState.scheduled ||
              r.state == ReminderState.due ||
              r.state == ReminderState.snoozed)) {
        recurring += 1;
      }
    }
    return (due: due, scheduled: scheduled, recurring: recurring);
  }

  static AssistantReminderDraft _buildFallbackDraft(
    String prompt,
    AppPreferences preferences,
    DateTime now,
  ) {
    final cleanedTitle = prompt.replaceAll(RegExp(r'\s+'), ' ').trim();
    return AssistantReminderDraft(
      title: cleanedTitle.isEmpty ? 'New Reminder' : cleanedTitle,
      kind: ReminderKind.oneShotDatetime,
      alertMode: preferences.defaultAlertMode,
      sticky: preferences.defaultStickyFor(preferences.defaultAlertMode),
      triggerAt: DateTime(
        now.year,
        now.month,
        now.day,
        now.hour,
        now.minute,
      ).add(const Duration(hours: 1)),
      sourceTranscript: prompt,
      source: AssistantDraftSource.aiAssistant,
    );
  }
}

class _HostedProxyAttemptResult {
  const _HostedProxyAttemptResult({
    this.parsed,
    required this.quota,
    this.quotaExhaustedMessage,
  });

  final ParsedLlmIntent? parsed;
  final ProxyQuotaStatus quota;
  final String? quotaExhaustedMessage;
}
