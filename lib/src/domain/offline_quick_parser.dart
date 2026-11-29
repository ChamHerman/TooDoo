import 'app_preferences.dart';
import 'assistant_models.dart';
import 'reminder.dart';
import 'schedule_rule.dart';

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
  static final RegExp _dayKeywordRegex = RegExp(
    r'\b(today|tomorrow)\b',
    caseSensitive: false,
  );
  static final RegExp _alarmKeywordRegex = RegExp(
    r'\b(?:as\s+an?\s+alarm|loud\s+alarm|alarm|ring)\b',
    caseSensitive: false,
  );
  static final RegExp _normalKeywordRegex = RegExp(
    r'\b(?:normal\s+notification|normal\s+alert|normal)\b',
    caseSensitive: false,
  );
  static final RegExp _notStickyRegex = RegExp(
    r'\b(?:not\s+sticky|non[-\s]?sticky)\b',
    caseSensitive: false,
  );
  static final RegExp _stickyRegex = RegExp(
    r'\bsticky\b',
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

    var working = normalized;
    AlertMode alertMode = defaults.defaultAlertMode;
    bool? explicitSticky;

    if (_alarmKeywordRegex.hasMatch(working)) {
      alertMode = AlertMode.alarm;
      working = working.replaceAll(_alarmKeywordRegex, ' ');
    } else if (_normalKeywordRegex.hasMatch(working)) {
      alertMode = AlertMode.normal;
      working = working.replaceAll(_normalKeywordRegex, ' ');
    }

    if (_notStickyRegex.hasMatch(working)) {
      explicitSticky = false;
      working = working.replaceAll(_notStickyRegex, ' ');
    } else if (_stickyRegex.hasMatch(working)) {
      explicitSticky = true;
      working = working.replaceAll(_stickyRegex, ' ');
    }

    final sticky = explicitSticky ?? defaults.defaultStickyFor(alertMode);

    final recurringMatch = _recurringRegex.firstMatch(working);
    if (recurringMatch != null) {
      final value = int.tryParse(recurringMatch.group(1)!) ?? 0;
      if (value < 1) {
        return const OfflineParseResult(
          hint: 'Interval must be at least 1 minute, hour, or day.',
        );
      }
      final unit = _parseIntervalUnit(recurringMatch.group(2)!);
      final title = _cleanTitle(
        working.replaceFirst(recurringMatch.group(0)!, ' '),
      );
      if (title.isEmpty) {
        return const OfflineParseResult(
          hint: 'Include a Reminder title alongside the repeat interval.',
        );
      }
      final rule = ScheduleRule(
        intervalValue: value,
        intervalUnit: unit,
        anchorMode: AnchorMode.fixedClock,
      );
      final firstTrigger =
          ScheduleCalculator.computeNextTrigger(
            anchorTime: now,
            rule: rule,
            totalIssuedCount: 0,
          ) ??
          now;
      return OfflineParseResult(
        draft: AssistantReminderDraft(
          title: title,
          kind: ReminderKind.recurring,
          alertMode: alertMode,
          sticky: sticky,
          triggerAt: firstTrigger,
          scheduleRule: rule,
          sourceTranscript: normalized,
        ),
      );
    }

    final countdownMatch = _countdownRegex.firstMatch(working);
    if (countdownMatch != null) {
      final value = int.tryParse(countdownMatch.group(1)!) ?? 0;
      if (value < 1) {
        return const OfflineParseResult(
          hint: 'Countdown offset must be at least 1 minute or hour.',
        );
      }
      final rawUnit = countdownMatch.group(2)!.toLowerCase();
      final offset = rawUnit.startsWith('h')
          ? Duration(hours: value)
          : Duration(minutes: value);
      final title = _cleanTitle(
        working.replaceFirst(countdownMatch.group(0)!, ' '),
      );
      if (title.isEmpty) {
        return const OfflineParseResult(
          hint: 'Include a Reminder title alongside the Countdown duration.',
        );
      }
      return OfflineParseResult(
        draft: AssistantReminderDraft(
          title: title,
          kind: ReminderKind.countdown,
          alertMode: alertMode,
          sticky: sticky,
          triggerAt: now.add(offset),
          countdownOffset: offset,
          timezoneAnchor: TimezoneAnchor.utcInstant,
          sourceTranscript: normalized,
        ),
      );
    }

    final timeMatch = _timeOfDayRegex.firstMatch(working);
    if (timeMatch != null) {
      final parsedTime = _extractHourMinute(timeMatch);
      if (parsedTime != null) {
        final dayMatch = _dayKeywordRegex.firstMatch(working);
        final dayKeyword = dayMatch?.group(1)?.toLowerCase();
        var cleaned = working.replaceFirst(timeMatch.group(0)!, ' ');
        if (dayMatch != null) {
          cleaned = cleaned.replaceFirst(dayMatch.group(0)!, ' ');
        }
        final title = _cleanTitle(cleaned);
        if (title.isEmpty) {
          return const OfflineParseResult(
            hint: 'Include a Reminder title alongside the scheduled time.',
          );
        }

        final target = _resolveScheduledDateTime(
          now: now,
          hour: parsedTime.hour,
          minute: parsedTime.minute,
          dayKeyword: dayKeyword,
        );
        return OfflineParseResult(
          draft: AssistantReminderDraft(
            title: title,
            kind: ReminderKind.oneShotDatetime,
            alertMode: alertMode,
            sticky: sticky,
            triggerAt: target,
            sourceTranscript: normalized,
          ),
        );
      }
    }

    return const OfflineParseResult(
      hint: 'No offline shortcut matched. Tap "Refine with AI" or edit like "in 20m", "every 2h", or "at 8pm".',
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
    String? dayKeyword,
  }) {
    final todayCandidate = DateTime(now.year, now.month, now.day, hour, minute);
    if (dayKeyword == 'tomorrow') {
      return todayCandidate.add(const Duration(days: 1));
    }
    if (dayKeyword == 'today') {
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
