import 'dart:convert';

import 'app_preferences.dart';
import 'assistant_models.dart';
import 'hosted_proxy_config.dart';
import 'reminder.dart';
import 'schedule_rule.dart';

/// Allowed structured intents emitted by the scoped LLM assistant.
enum AssistantIntentType {
  createReminder('create_reminder'),
  updateReminder('update_reminder'),
  snoozeReminder('snooze_reminder'),
  completeReminder('complete_reminder'),
  archiveReminder('archive_reminder'),
  deleteReminder('delete_reminder'),
  queryReminders('query_reminders'),
  askClarification('ask_clarification');

  const AssistantIntentType(this.wireKey);

  final String wireKey;

  static AssistantIntentType? tryFromWire(String? raw) {
    for (final value in values) {
      if (value.wireKey == raw) {
        return value;
      }
    }
    return null;
  }
}

/// Compact (<200 tokens) prompt constants and strict privacy-boundary encoders.
abstract final class ScopedAssistantPrompt {
  static const int maxClarificationTurns = 2;

  /// Strictly under 200 tokens (<500 chars), enforcing JSON-only output without LLMLingua.
  static const String systemPrompt =
      'JSON only with "action": '
      'create_reminder(title,kind[one_shot|countdown|recurring],trigger_iso?,delay_minutes?,interval_value?,interval_unit[minutes|hours|days]?,alert_mode[normal|alarm]?,sticky?)|'
      'update_reminder|snooze_reminder(snooze_minutes)|complete_reminder|archive_reminder|delete_reminder|query_reminders'
      '(title_keywords?,target_states[scheduled|due|snoozed|completed|archived]?,time_range?,new_title?,new_trigger_iso?,alert_mode?,sticky?)|'
      'ask_clarification(question,quick_reply_chips[]).';

  static const String schemaRetryHint =
      'Invalid JSON or missing action fields. Reply with one raw JSON object only matching the allowed schema.';

  /// Builds the strict scoped request map containing `{prompt, conversation_history,
  /// context_summary, client_timestamp}` (with aggregate counts only and optional
  /// proxy `install_token`).
  static Map<String, Object?> buildScopedPayloadMap({
    required String prompt,
    required List<AssistantHistoryMessage> history,
    required DateTime now,
    required String timezone,
    required int dueCount,
    required int scheduledCount,
    required int recurringCount,
    String? installToken,
  }) {
    final timestampIso = now.toIso8601String();
    final rawToken = installToken?.trim();
    final cleanToken = (rawToken != null && rawToken.isNotEmpty)
        ? rawToken
        : null;
    return <String, Object?>{
      'prompt': prompt.trim(),
      'conversation_history': [
        for (final turn in history)
          {'role': turn.role, 'content': turn.content},
      ],
      'context_summary': <String, Object?>{
        'local_timestamp': timestampIso,
        'timezone': timezone,
        'due_count': dueCount,
        'scheduled_count': scheduledCount,
        'recurring_count': recurringCount,
      },
      'client_timestamp': timestampIso,
      'install_token': ?cleanToken,
    };
  }

  /// Encodes strictly `{prompt, conversation_history, context_summary, client_timestamp}`
  /// containing aggregate counts only and zero Reminder titles, notes, or History.
  static String encodeScopedUserMessage({
    required String prompt,
    required List<AssistantHistoryMessage> history,
    required DateTime now,
    required String timezone,
    required int dueCount,
    required int scheduledCount,
    required int recurringCount,
  }) {
    return jsonEncode(
      buildScopedPayloadMap(
        prompt: prompt,
        history: history,
        now: now,
        timezone: timezone,
        dueCount: dueCount,
        scheduledCount: scheduledCount,
        recurringCount: recurringCount,
      ),
    );
  }
}

/// Conversational turn retained during an in-progress clarification flow.
class AssistantHistoryMessage {
  const AssistantHistoryMessage({required this.role, required this.content});

  final String role;
  final String content;
}

/// On-device filter resolved strictly locally against SQLite Reminder rows.
class LocalReminderFilter {
  const LocalReminderFilter({
    this.titleKeywords = const [],
    this.targetStates = const [],
    this.timeRangeLabel,
    this.startAt,
    this.endAt,
  });

  final List<String> titleKeywords;
  final List<ReminderState> targetStates;
  final String? timeRangeLabel;
  final DateTime? startAt;
  final DateTime? endAt;

  static const Set<ReminderState> defaultActiveStates = {
    ReminderState.due,
    ReminderState.scheduled,
    ReminderState.snoozed,
  };

  /// Resolves matching [Reminder] entities exclusively on-device.
  ///
  /// When [mutableOnly] is `true`, only active Scheduled/Due/Snoozed Reminders can
  /// be targeted so History (Completed/Archived) and Trash (Deleted) remain immutable.
  List<Reminder> resolveMatches(
    List<Reminder> allReminders,
    DateTime now, {
    bool mutableOnly = false,
  }) {
    final requested = targetStates
        .where((s) => s != ReminderState.deleted)
        .toSet();
    final effectiveStates = mutableOnly
        ? (requested.isEmpty
              ? defaultActiveStates
              : requested.intersection(defaultActiveStates))
        : (requested.isEmpty ? defaultActiveStates : requested);
    if (effectiveStates.isEmpty) {
      return const [];
    }

    final normalizedKeywords = titleKeywords
        .map((k) => k.trim().toLowerCase())
        .where((k) => k.isNotEmpty)
        .toList(growable: false);

    return allReminders
        .where((reminder) {
          if (!effectiveStates.contains(reminder.state)) {
            return false;
          }
          if (normalizedKeywords.isNotEmpty) {
            final titleLower = reminder.title.toLowerCase();
            for (final keyword in normalizedKeywords) {
              if (!titleLower.contains(keyword)) {
                return false;
              }
            }
          }
          return _matchesTimeRange(reminder, now);
        })
        .toList(growable: false);
  }

  bool _matchesTimeRange(Reminder reminder, DateTime now) {
    final anchor = reminder.nextTriggerAt;
    if (startAt != null && anchor.isBefore(startAt!)) {
      return false;
    }
    if (endAt != null && anchor.isAfter(endAt!)) {
      return false;
    }
    switch (timeRangeLabel?.trim().toLowerCase()) {
      case null:
      case '':
        return true;
      case 'today':
        return anchor.year == now.year &&
            anchor.month == now.month &&
            anchor.day == now.day;
      case 'tomorrow':
        final tomorrow = DateTime(now.year, now.month, now.day + 1);
        return anchor.year == tomorrow.year &&
            anchor.month == tomorrow.month &&
            anchor.day == tomorrow.day;
      case 'due':
        return reminder.state == ReminderState.due || anchor.isBefore(now);
      case 'this_week':
        return !anchor.isBefore(DateTime(now.year, now.month, now.day)) &&
            anchor.isBefore(DateTime(now.year, now.month, now.day + 7));
      default:
        return true;
    }
  }
}

/// Interactive clarification question + tappable chips from the Assistant.
class AssistantClarificationPrompt {
  const AssistantClarificationPrompt({
    required this.question,
    required this.quickReplyChips,
  });

  final String question;
  final List<String> quickReplyChips;
}

/// Read-only local SQLite query results displayed inline without mutation.
class AssistantQuerySummary {
  const AssistantQuerySummary({
    required this.matches,
    required this.summaryLabel,
  });

  final List<Reminder> matches;
  final String summaryLabel;
}

/// Proposed single or bulk mutation held strictly inside the 1-tap Confirmation Card.
class AssistantPendingAction {
  const AssistantPendingAction._({
    required this.type,
    this.createDraft,
    this.targets = const [],
    this.snoozeDuration,
    this.newTitle,
    this.newTriggerAt,
    this.newCountdownOffset,
    this.newAlertMode,
    this.newSticky,
    this.sourcePrompt = '',
  });

  factory AssistantPendingAction.createDraft(AssistantReminderDraft draft) {
    return AssistantPendingAction._(
      type: AssistantIntentType.createReminder,
      createDraft: draft,
      sourcePrompt: draft.sourceTranscript,
    );
  }

  factory AssistantPendingAction.fromTargetAction({
    required AssistantIntentType type,
    required List<Reminder> targets,
    Duration? snoozeDuration,
    String? newTitle,
    DateTime? newTriggerAt,
    Duration? newCountdownOffset,
    AlertMode? newAlertMode,
    bool? newSticky,
    String sourcePrompt = '',
  }) {
    assert(type != AssistantIntentType.createReminder);
    assert(type != AssistantIntentType.queryReminders);
    assert(type != AssistantIntentType.askClarification);
    return AssistantPendingAction._(
      type: type,
      targets: List.unmodifiable(targets),
      snoozeDuration: snoozeDuration,
      newTitle: newTitle,
      newTriggerAt: newTriggerAt,
      newCountdownOffset: newCountdownOffset,
      newAlertMode: newAlertMode,
      newSticky: newSticky,
      sourcePrompt: sourcePrompt,
    );
  }

  final AssistantIntentType type;
  final AssistantReminderDraft? createDraft;
  final List<Reminder> targets;
  final Duration? snoozeDuration;
  final String? newTitle;
  final DateTime? newTriggerAt;
  final Duration? newCountdownOffset;
  final AlertMode? newAlertMode;
  final bool? newSticky;
  final String sourcePrompt;

  bool get isCreate => type == AssistantIntentType.createReminder;

  bool get canEditSingleInSheet =>
      (isCreate && createDraft != null) || (!isCreate && targets.length == 1);

  AssistantPendingAction withCreateDraft(AssistantReminderDraft draft) {
    return AssistantPendingAction.createDraft(draft);
  }

  /// Builds an [AssistantReminderDraft] pre-populated with AI-proposed edits over
  /// a single existing Reminder when routing `update_reminder` to QuickCreateSheet.
  AssistantReminderDraft? toEditOverlayDraft(AppPreferences defaults) {
    if (isCreate) {
      return createDraft;
    }
    if (targets.length != 1) {
      return null;
    }
    final target = targets.single;
    return AssistantReminderDraft(
      title: newTitle ?? target.title,
      kind: newCountdownOffset != null ? ReminderKind.countdown : target.kind,
      alertMode: newAlertMode ?? target.alertMode,
      sticky: newSticky ?? target.sticky,
      triggerAt: newTriggerAt ?? target.nextTriggerAt,
      countdownOffset: newCountdownOffset,
      scheduleRule: target.scheduleRule,
      followUpNag: target.followUpNag,
      timezoneAnchor: target.timezoneAnchor,
      sourceTranscript: sourcePrompt,
      source: AssistantDraftSource.aiAssistant,
    );
  }

  String describeHeadline() {
    if (isCreate && createDraft != null) {
      return createDraft!.title;
    }
    final count = targets.length;
    final noun = count == 1 ? 'Reminder' : 'Reminders';
    switch (type) {
      case AssistantIntentType.updateReminder:
        return 'Update $count $noun';
      case AssistantIntentType.snoozeReminder:
        final mins = snoozeDuration?.inMinutes ?? 15;
        return 'Snooze $count $noun · +${mins}m';
      case AssistantIntentType.completeReminder:
        return 'Complete $count $noun';
      case AssistantIntentType.archiveReminder:
        return 'Archive $count $noun';
      case AssistantIntentType.deleteReminder:
        return 'Delete $count $noun';
      case AssistantIntentType.createReminder:
      case AssistantIntentType.queryReminders:
      case AssistantIntentType.askClarification:
        return '';
    }
  }

  /// Human-readable change summary shown inside the Confirmation Card for edits.
  List<String> describeProposedChanges() {
    if (type != AssistantIntentType.updateReminder) {
      return const [];
    }
    final lines = <String>[];
    if (newTitle != null) lines.add('Title -> "$newTitle"');
    if (newTriggerAt != null) {
      lines.add('Time -> ${newTriggerAt!.toLocal()}');
    }
    if (newCountdownOffset != null) {
      lines.add('Countdown -> ${newCountdownOffset!.inMinutes}m');
    }
    if (newAlertMode != null) {
      lines.add(
        'Alert Mode -> ${newAlertMode == AlertMode.alarm ? 'Alarm' : 'Normal'}',
      );
    }
    if (newSticky != null) {
      lines.add('Sticky -> ${newSticky! ? 'On' : 'Dismissible'}');
    }
    return lines;
  }
}

/// Complete outcome from a single AI Assistant prompt turn.
class AssistantTurnOutcome {
  const AssistantTurnOutcome({
    this.pendingAction,
    this.querySummary,
    this.clarification,
    this.manualHandoffRequired = false,
    this.manualHandoffDraft,
    this.errorMessage,
    this.usedSchemaRetry = false,
    this.quotaStatus,
  });

  final AssistantPendingAction? pendingAction;
  final AssistantQuerySummary? querySummary;
  final AssistantClarificationPrompt? clarification;
  final bool manualHandoffRequired;
  final AssistantReminderDraft? manualHandoffDraft;
  final String? errorMessage;
  final bool usedSchemaRetry;
  final ProxyQuotaStatus? quotaStatus;
}

/// Parsed raw LLM intent before local SQLite target resolution.
class ParsedLlmIntent {
  const ParsedLlmIntent({
    required this.type,
    this.createDraft,
    this.filter,
    this.snoozeMinutes,
    this.newTitle,
    this.newTriggerAt,
    this.newCountdownOffset,
    this.newAlertMode,
    this.newSticky,
    this.clarification,
  });

  final AssistantIntentType type;
  final AssistantReminderDraft? createDraft;
  final LocalReminderFilter? filter;
  final int? snoozeMinutes;
  final String? newTitle;
  final DateTime? newTriggerAt;
  final Duration? newCountdownOffset;
  final AlertMode? newAlertMode;
  final bool? newSticky;
  final AssistantClarificationPrompt? clarification;
}

/// Parses strict JSON intent objects returned by OpenAI-compatible LLMs.
abstract final class ScopedLlmResponseParser {
  static ParsedLlmIntent parse({
    required String rawContent,
    required String sourcePrompt,
    required DateTime now,
    required AppPreferences defaults,
  }) {
    final cleaned = _stripMarkdownFences(rawContent.trim());
    final decoded = jsonDecode(cleaned);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Expected root JSON object');
    }
    final action = AssistantIntentType.tryFromWire(
      decoded['action'] as String?,
    );
    if (action == null) {
      throw const FormatException('Unsupported or missing "action"');
    }

    switch (action) {
      case AssistantIntentType.createReminder:
        return ParsedLlmIntent(
          type: action,
          createDraft: _parseCreateDraft(decoded, sourcePrompt, now, defaults),
        );
      case AssistantIntentType.askClarification:
        final question = (decoded['question'] as String? ?? '').trim();
        if (question.isEmpty) {
          throw const FormatException('ask_clarification requires "question"');
        }
        final chipsRaw = decoded['quick_reply_chips'];
        final chips = <String>[
          if (chipsRaw is List)
            for (final item in chipsRaw)
              if (item is String && item.trim().isNotEmpty) item.trim(),
        ];
        return ParsedLlmIntent(
          type: action,
          clarification: AssistantClarificationPrompt(
            question: question,
            quickReplyChips: chips.take(4).toList(growable: false),
          ),
        );
      case AssistantIntentType.queryReminders:
        return ParsedLlmIntent(
          type: action,
          filter: _parseFilter(decoded, allowHistoryStates: true),
        );
      case AssistantIntentType.snoozeReminder:
        final snoozeMinutes = _parsePositiveInt(decoded['snooze_minutes']);
        if (snoozeMinutes == null) {
          throw const FormatException(
            'snooze_reminder requires positive "snooze_minutes"',
          );
        }
        return ParsedLlmIntent(
          type: action,
          filter: _parseFilter(decoded, allowHistoryStates: false),
          snoozeMinutes: snoozeMinutes,
        );
      case AssistantIntentType.updateReminder:
        final newTitle = (decoded['new_title'] as String?)?.trim();
        final newTriggerIso = (decoded['new_trigger_iso'] as String?)?.trim();
        final newTriggerAt = newTriggerIso != null && newTriggerIso.isNotEmpty
            ? DateTime.tryParse(newTriggerIso)?.toLocal()
            : null;
        if (newTriggerIso != null &&
            newTriggerIso.isNotEmpty &&
            newTriggerAt == null) {
          throw const FormatException('Invalid new_trigger_iso');
        }
        final newDelayMins = _parsePositiveInt(decoded['new_delay_minutes']);
        final newAlertMode = _parseAlertMode(decoded['alert_mode'] as String?);
        final stickyRaw = decoded['sticky'];
        final newSticky = stickyRaw is bool ? stickyRaw : null;
        if ((newTitle == null || newTitle.isEmpty) &&
            newTriggerAt == null &&
            newDelayMins == null &&
            newAlertMode == null &&
            newSticky == null) {
          throw const FormatException(
            'update_reminder requires at least one change',
          );
        }
        return ParsedLlmIntent(
          type: action,
          filter: _parseFilter(decoded, allowHistoryStates: false),
          newTitle: (newTitle == null || newTitle.isEmpty) ? null : newTitle,
          newTriggerAt: newTriggerAt,
          newCountdownOffset: newDelayMins != null
              ? Duration(minutes: newDelayMins)
              : null,
          newAlertMode: newAlertMode,
          newSticky: newSticky,
        );
      case AssistantIntentType.completeReminder:
      case AssistantIntentType.archiveReminder:
      case AssistantIntentType.deleteReminder:
        return ParsedLlmIntent(
          type: action,
          filter: _parseFilter(decoded, allowHistoryStates: false),
        );
    }
  }

  static AssistantReminderDraft _parseCreateDraft(
    Map<String, dynamic> decoded,
    String sourcePrompt,
    DateTime now,
    AppPreferences defaults,
  ) {
    final title = (decoded['title'] as String? ?? '').trim();
    if (title.isEmpty) {
      throw const FormatException('create_reminder requires non-empty title');
    }
    final alertMode =
        _parseAlertMode(decoded['alert_mode'] as String?) ??
        defaults.defaultAlertMode;
    final stickyRaw = decoded['sticky'];
    final sticky = stickyRaw is bool
        ? stickyRaw
        : defaults.defaultStickyFor(alertMode);

    final kindRaw = (decoded['kind'] as String? ?? '').trim().toLowerCase();
    final delayMinutes = _parsePositiveInt(decoded['delay_minutes']);
    final intervalValue = _parsePositiveInt(decoded['interval_value']);
    final intervalUnitRaw = (decoded['interval_unit'] as String?)
        ?.trim()
        .toLowerCase();
    final triggerIso = (decoded['trigger_iso'] as String?)?.trim();
    final parsedTrigger = triggerIso != null && triggerIso.isNotEmpty
        ? DateTime.tryParse(triggerIso)?.toLocal()
        : null;
    if (triggerIso != null && triggerIso.isNotEmpty && parsedTrigger == null) {
      throw const FormatException('Invalid trigger_iso');
    }

    if (kindRaw == 'recurring' ||
        (intervalValue != null && intervalUnitRaw != null)) {
      if (intervalValue == null || intervalUnitRaw == null) {
        throw const FormatException(
          'Recurring reminder requires interval_value and interval_unit',
        );
      }
      final unit = switch (intervalUnitRaw) {
        'minutes' || 'minute' || 'm' => IntervalUnit.minutes,
        'hours' || 'hour' || 'h' => IntervalUnit.hours,
        'days' || 'day' || 'd' => IntervalUnit.days,
        _ => throw const FormatException('Unsupported interval_unit'),
      };
      final rule = ScheduleRule(
        intervalValue: intervalValue,
        intervalUnit: unit,
      );
      final firstTrigger =
          parsedTrigger ??
          ScheduleCalculator.computeNextTrigger(
            anchorTime: now,
            rule: rule,
            totalIssuedCount: 0,
          );
      return AssistantReminderDraft(
        title: title,
        kind: ReminderKind.recurring,
        alertMode: alertMode,
        sticky: sticky,
        triggerAt: firstTrigger,
        scheduleRule: rule,
        sourceTranscript: sourcePrompt,
        hasExplicitSticky: stickyRaw is bool,
        source: AssistantDraftSource.aiAssistant,
      );
    }

    if (kindRaw == 'countdown' ||
        (delayMinutes != null && parsedTrigger == null)) {
      if (delayMinutes == null) {
        throw const FormatException(
          'Countdown requires positive delay_minutes',
        );
      }
      final mins = delayMinutes.clamp(1, 10080);
      final offset = Duration(minutes: mins);
      return AssistantReminderDraft(
        title: title,
        kind: ReminderKind.countdown,
        alertMode: alertMode,
        sticky: sticky,
        countdownOffset: offset,
        triggerAt: now.add(offset),
        sourceTranscript: sourcePrompt,
        hasExplicitSticky: stickyRaw is bool,
        source: AssistantDraftSource.aiAssistant,
      );
    }

    final triggerAt =
        parsedTrigger ??
        (delayMinutes != null
            ? now.add(Duration(minutes: delayMinutes))
            : null);
    if (triggerAt == null) {
      throw const FormatException(
        'create_reminder requires trigger_iso, delay_minutes, or interval',
      );
    }
    return AssistantReminderDraft(
      title: title,
      kind: ReminderKind.oneShotDatetime,
      alertMode: alertMode,
      sticky: sticky,
      triggerAt: triggerAt,
      sourceTranscript: sourcePrompt,
      hasExplicitSticky: stickyRaw is bool,
      source: AssistantDraftSource.aiAssistant,
    );
  }

  static LocalReminderFilter _parseFilter(
    Map<String, dynamic> decoded, {
    required bool allowHistoryStates,
  }) {
    final kwRaw = decoded['title_keywords'];
    final keywords = <String>[
      if (kwRaw is List)
        for (final item in kwRaw)
          if (item is String && item.trim().isNotEmpty) item.trim(),
    ];

    final statesRaw = decoded['target_states'];
    final states = <ReminderState>[];
    if (statesRaw is List) {
      for (final raw in statesRaw) {
        if (raw is String) {
          final parsed = _tryParseState(raw);
          if (parsed != null &&
              parsed != ReminderState.deleted &&
              (allowHistoryStates ||
                  LocalReminderFilter.defaultActiveStates.contains(parsed))) {
            states.add(parsed);
          }
        }
      }
    }

    final rangeRaw = decoded['time_range'];
    String? rangeLabel;
    DateTime? startAt;
    DateTime? endAt;
    if (rangeRaw is String) {
      rangeLabel = rangeRaw.trim();
    } else if (rangeRaw is Map<String, dynamic>) {
      rangeLabel = (rangeRaw['preset'] as String?)?.trim();
      final startIso = rangeRaw['start_iso'] as String?;
      final endIso = rangeRaw['end_iso'] as String?;
      if (startIso != null && startIso.isNotEmpty) {
        startAt = DateTime.tryParse(startIso)?.toLocal();
      }
      if (endIso != null && endIso.isNotEmpty) {
        endAt = DateTime.tryParse(endIso)?.toLocal();
      }
    }

    return LocalReminderFilter(
      titleKeywords: keywords,
      targetStates: states,
      timeRangeLabel: rangeLabel,
      startAt: startAt,
      endAt: endAt,
    );
  }

  static ReminderState? _tryParseState(String raw) {
    final normalized = raw.trim().toLowerCase();
    for (final state in ReminderState.values) {
      if (state.storageKey == normalized) {
        return state;
      }
    }
    return null;
  }

  static AlertMode? _parseAlertMode(String? raw) {
    if (raw == null) return null;
    final normalized = raw.trim().toLowerCase();
    if (normalized == 'alarm') return AlertMode.alarm;
    if (normalized == 'normal') return AlertMode.normal;
    return null;
  }

  static int? _parsePositiveInt(Object? raw) {
    if (raw is int && raw > 0) return raw;
    if (raw is num && raw > 0) return raw.round();
    if (raw is String) {
      final parsed = int.tryParse(raw.trim());
      if (parsed != null && parsed > 0) return parsed;
    }
    return null;
  }

  static String _stripMarkdownFences(String raw) {
    if (!raw.startsWith('```')) {
      return raw;
    }
    final firstNewline = raw.indexOf('\n');
    final body = firstNewline >= 0 ? raw.substring(firstNewline + 1) : raw;
    final endFence = body.lastIndexOf('```');
    return (endFence >= 0 ? body.substring(0, endFence) : body).trim();
  }
}
