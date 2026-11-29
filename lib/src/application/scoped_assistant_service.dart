import 'dart:async';
import 'dart:convert';

import '../data/assistant_http_client.dart';
import '../domain/app_preferences.dart';
import '../domain/assistant_models.dart';
import '../domain/byok_config.dart';
import '../domain/platform_contracts.dart';
import '../domain/reminder.dart';
import '../domain/scoped_assistant.dart';

/// Privacy-preserving scoped LLM assistant orchestrator with bounded schema retry
/// and 2-turn clarification capping.
abstract final class ScopedAssistantService {
  static Future<AssistantTurnOutcome> runTurn({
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
    final trimmedPrompt = prompt.trim();
    if (trimmedPrompt.isEmpty) {
      return const AssistantTurnOutcome(
        errorMessage: 'Type or dictate a Reminder request first.',
      );
    }

    if (!byokConfig.isConfigured) {
      return const AssistantTurnOutcome(
        errorMessage: 'Configure a BYOK AI endpoint in Settings, or use offline shortcuts like "in 20m", "every 2h", "at 8pm", or "tomorrow".',
      );
    }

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
      prompt: trimmedPrompt,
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
          sourcePrompt: trimmedPrompt,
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
          sourcePrompt: trimmedPrompt,
          now: now,
          defaults: preferences,
        );
      }

      return _resolveLocally(
        parsed: parsed,
        prompt: trimmedPrompt,
        clarificationTurnsUsed: clarificationTurnsUsed,
        allReminders: allReminders,
        preferences: preferences,
        now: now,
        usedRetry: usedRetry,
      );
    } on FormatException {
      return AssistantTurnOutcome(
        manualHandoffRequired: true,
        manualHandoffDraft: _buildFallbackDraft(
          trimmedPrompt,
          preferences,
          now,
        ),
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

  static AssistantTurnOutcome _resolveLocally({
    required ParsedLlmIntent parsed,
    required String prompt,
    required int clarificationTurnsUsed,
    required List<Reminder> allReminders,
    required AppPreferences preferences,
    required DateTime now,
    required bool usedRetry,
  }) {
    switch (parsed.type) {
      case AssistantIntentType.createReminder:
        return AssistantTurnOutcome(
          pendingAction: AssistantPendingAction.createDraft(
            parsed.createDraft!,
          ),
          usedSchemaRetry: usedRetry,
        );
      case AssistantIntentType.askClarification:
        if (clarificationTurnsUsed >=
            ScopedAssistantPrompt.maxClarificationTurns) {
          return AssistantTurnOutcome(
            manualHandoffRequired: true,
            manualHandoffDraft: _buildFallbackDraft(prompt, preferences, now),
            usedSchemaRetry: usedRetry,
            errorMessage:
                'Clarification limit reached (${ScopedAssistantPrompt.maxClarificationTurns} turns). Tap "Edit in Sheet" to complete manually.',
          );
        }
        return AssistantTurnOutcome(
          clarification: parsed.clarification,
          usedSchemaRetry: usedRetry,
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
