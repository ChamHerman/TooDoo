import 'app_preferences.dart';
import 'assistant_models.dart';
import 'reminder.dart';
import 'schedule_rule.dart';

enum _DayAnchor { today, tomorrow }

/// Deterministic zero-network parser for common Countdown, Recurring Schedule,
/// and time-of-day Reminder shortcuts.
class OfflineQuickParser {
  const OfflineQuickParser._();

  static final RegExp _recurringRegex = RegExp(
    r'\bevery\s+(\d+)\s*(minutes?|mins?|min|m|hours?|hrs?|hr|h|days?|d)\b',
    caseSensitive: false,
  );
  static final RegExp _countdownRegex = RegExp(
    r'\bin\s+(\d+)\s*(minutes?|mins?|min|m|hours?|hrs?|hr|h)\b',
    caseSensitive: false,
  );
  static final RegExp _timeOfDayRegex = RegExp(
    r'(?:\bat\s+)?\b(\d{1,2})(?::(\d{2}))?\s*(am|pm)\b|\bat\s+(\d{1,2}):(\d{2})\b',
    caseSensitive: false,
  );
  static final RegExp _dayAnchorRegex = RegExp(
    r'\b(today|tomorrow)\b',
    caseSensitive: false,
  );
  static final RegExp _trailingModifierRegex = RegExp(
    r'(?:,|\s)+\b(as\s+an?\s+alarm|loud\s+alarm|normal\s+notification|normal\s+alert|not\s+sticky|non[-\s]?sticky|alarm|normal|sticky)\b\s*$',
    caseSensitive: false,
  );
  static final RegExp _leadPhraseRegex = RegExp(
    r'^(?:please\s+)?remind\s+me\s+(?:to\s+)?',
    caseSensitive: false,
  );

  static OfflineParseResult parse(
    String rawInput, {
    required DateTime now,
    required AppPreferences defaults,
  }) {
    final normalized = rawInput.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (normalized.isEmpty) {
      return const OfflineParseResult(
        hint:
            'Try "pay fees in 20m", "stretch every 2h", or "call mom at 8pm".',
      );
    }

    final modifiers = _extractTrailingModifiers(normalized, defaults);
    final working = modifiers.cleanedPrompt;

    return _parseRecurring(working, normalized, now, modifiers) ??
        _parseCountdown(working, normalized, now, modifiers) ??
        _parseTimeOrDay(working, normalized, now, modifiers) ??
        const OfflineParseResult(
          hint: 'No offline shortcut matched. Tap "Refine with AI" or edit like "in 20m", "every 2h", or "at 8pm".',
        );
  }

  static ({
    String cleanedPrompt,
    AlertMode alertMode,
    bool sticky,
    bool hasExplicitSticky,
  })
  _extractTrailingModifiers(String input, AppPreferences defaults) {
    var working = input;
    AlertMode? explicitMode;
    bool? explicitSticky;

    // Peel only trailing modifiers so nouns inside titles ("alarm clock", "engagement ring", "sticky notes") remain intact.
    while (true) {
      final match = _trailingModifierRegex.firstMatch(working);
      if (match == null) break;
      final token = match
          .group(1)!
          .toLowerCase()
          .replaceAll(RegExp(r'\s+'), ' ');
      if (token.contains('alarm')) {
        explicitMode ??= AlertMode.alarm;
      } else if (token.contains('normal')) {
        explicitMode ??= AlertMode.normal;
      } else if (token.contains('not') || token.contains('non')) {
        explicitSticky ??= false;
      } else if (token == 'sticky') {
        explicitSticky ??= true;
      }
      working = working.substring(0, match.start).trim();
    }

    final resolvedMode = explicitMode ?? defaults.defaultAlertMode;
    return (
      cleanedPrompt: working,
      alertMode: resolvedMode,
      sticky: explicitSticky ?? defaults.defaultStickyFor(resolvedMode),
      hasExplicitSticky: explicitSticky != null,
    );
  }

  static OfflineParseResult? _parseRecurring(
    String working,
    String sourceTranscript,
    DateTime now,
    ({
      String cleanedPrompt,
      AlertMode alertMode,
      bool sticky,
      bool hasExplicitSticky,
    })
    modifiers,
  ) {
    final match = _recurringRegex.firstMatch(working);
    if (match == null) return null;

    final value = int.tryParse(match.group(1)!) ?? 0;
    if (value < 1) {
      return const OfflineParseResult(
        hint: 'Interval must be at least 1 minute, hour, or day.',
      );
    }
    final title = _cleanTitle(working.replaceFirst(match.group(0)!, ' '));
    if (title.isEmpty) {
      return const OfflineParseResult(
        hint: 'Include a Reminder title alongside the repeat interval.',
      );
    }
    final rule = ScheduleRule(
      intervalValue: value,
      intervalUnit: _parseIntervalUnit(match.group(2)!),
      anchorMode: AnchorMode.fixedClock,
    );
    return OfflineParseResult(
      draft: AssistantReminderDraft(
        title: title,
        kind: ReminderKind.recurring,
        alertMode: modifiers.alertMode,
        sticky: modifiers.sticky,
        hasExplicitSticky: modifiers.hasExplicitSticky,
        triggerAt: ScheduleCalculator.computeNextTrigger(
          anchorTime: now,
          rule: rule,
          totalIssuedCount: 0,
        ),
        scheduleRule: rule,
        sourceTranscript: sourceTranscript,
      ),
    );
  }

  static OfflineParseResult? _parseCountdown(
    String working,
    String sourceTranscript,
    DateTime now,
    ({
      String cleanedPrompt,
      AlertMode alertMode,
      bool sticky,
      bool hasExplicitSticky,
    })
    modifiers,
  ) {
    final match = _countdownRegex.firstMatch(working);
    if (match == null) return null;

    final value = int.tryParse(match.group(1)!) ?? 0;
    if (value < 1) {
      return const OfflineParseResult(
        hint: 'Countdown offset must be at least 1 minute or hour.',
      );
    }
    final offset = match.group(2)!.toLowerCase().startsWith('h')
        ? Duration(hours: value)
        : Duration(minutes: value);
    final title = _cleanTitle(working.replaceFirst(match.group(0)!, ' '));
    if (title.isEmpty) {
      return const OfflineParseResult(
        hint: 'Include a Reminder title alongside the Countdown duration.',
      );
    }
    return OfflineParseResult(
      draft: AssistantReminderDraft(
        title: title,
        kind: ReminderKind.countdown,
        alertMode: modifiers.alertMode,
        sticky: modifiers.sticky,
        hasExplicitSticky: modifiers.hasExplicitSticky,
        triggerAt: now.add(offset),
        countdownOffset: offset,
        timezoneAnchor: TimezoneAnchor.utcInstant,
        sourceTranscript: sourceTranscript,
      ),
    );
  }

  static OfflineParseResult? _parseTimeOrDay(
    String working,
    String sourceTranscript,
    DateTime now,
    ({
      String cleanedPrompt,
      AlertMode alertMode,
      bool sticky,
      bool hasExplicitSticky,
    })
    modifiers,
  ) {
    final timeMatch = _timeOfDayRegex.firstMatch(working);
    final dayMatch = _dayAnchorRegex.firstMatch(working);
    if (timeMatch == null && dayMatch == null) {
      return null;
    }

    final parsedTime = timeMatch != null ? _extractHourMinute(timeMatch) : null;
    if (timeMatch != null && parsedTime == null) {
      return const OfflineParseResult(hint: 'Enter a valid clock time.');
    }

    final dayAnchor = switch (dayMatch?.group(1)?.toLowerCase()) {
      'today' => _DayAnchor.today,
      'tomorrow' => _DayAnchor.tomorrow,
      _ => null,
    };

    // Bare "today" without a time cannot infer a schedule; bare "tomorrow" defaults cleanly to 09:00.
    if (parsedTime == null && dayAnchor != _DayAnchor.tomorrow) {
      return null;
    }

    final hour = parsedTime?.hour ?? 9;
    final minute = parsedTime?.minute ?? 0;
    final target = _resolveScheduledDateTime(
      now: now,
      hour: hour,
      minute: minute,
      dayAnchor: dayAnchor,
    );
    if (!target.isAfter(now)) {
      return const OfflineParseResult(
        hint: 'That time has already passed today. Choose a future time or specify "tomorrow".',
      );
    }

    var stripped = working;
    if (timeMatch != null) {
      stripped = stripped.replaceFirst(timeMatch.group(0)!, ' ');
    }
    if (dayMatch != null) {
      stripped = stripped.replaceFirst(dayMatch.group(0)!, ' ');
    }
    final title = _cleanTitle(stripped);
    if (title.isEmpty) {
      return const OfflineParseResult(
        hint: 'Include a Reminder title alongside the scheduled time.',
      );
    }

    return OfflineParseResult(
      draft: AssistantReminderDraft(
        title: title,
        kind: ReminderKind.oneShotDatetime,
        alertMode: modifiers.alertMode,
        sticky: modifiers.sticky,
        hasExplicitSticky: modifiers.hasExplicitSticky,
        triggerAt: target,
        sourceTranscript: sourceTranscript,
      ),
    );
  }

  static IntervalUnit _parseIntervalUnit(String token) {
    final lower = token.toLowerCase();
    if (lower.startsWith('h')) return IntervalUnit.hours;
    if (lower.startsWith('d')) return IntervalUnit.days;
    return IntervalUnit.minutes;
  }

  static ({int hour, int minute})? _extractHourMinute(RegExpMatch match) {
    final amPm = match.group(3)?.toLowerCase();
    final rawHour = int.tryParse((match.group(1) ?? match.group(4)) ?? '');
    final rawMin = int.tryParse((match.group(2) ?? match.group(5)) ?? '0');
    if (rawHour == null || rawMin == null || rawMin < 0 || rawMin > 59) {
      return null;
    }
    var hour = rawHour;
    if (amPm != null) {
      if (hour < 1 || hour > 12) return null;
      if (amPm == 'pm' && hour < 12) hour += 12;
      if (amPm == 'am' && hour == 12) hour = 0;
    } else if (hour < 0 || hour > 23) {
      return null;
    }
    return (hour: hour, minute: rawMin);
  }

  static DateTime _resolveScheduledDateTime({
    required DateTime now,
    required int hour,
    required int minute,
    _DayAnchor? dayAnchor,
  }) {
    final todayCandidate = DateTime(now.year, now.month, now.day, hour, minute);
    if (dayAnchor == _DayAnchor.tomorrow) {
      return todayCandidate.add(const Duration(days: 1));
    }
    if (dayAnchor == _DayAnchor.today) {
      return todayCandidate;
    }
    if (todayCandidate.isAfter(now)) {
      return todayCandidate;
    }
    return todayCandidate.add(const Duration(days: 1));
  }

  static String _cleanTitle(String raw) {
    var text = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    text = text.replaceFirst(_leadPhraseRegex, '').trim();
    text = text.replaceAll(RegExp(r'^[,.\-:\s]+|[,.\-:\s]+$'), '');
    if (text.isEmpty) return '';
    return '${text[0].toUpperCase()}${text.substring(1)}';
  }
}
