import 'reminder.dart';
import 'schedule_rule.dart';

/// Origin of an Assistant-produced draft before user confirmation.
enum AssistantDraftSource { offlineQuickParser, aiAssistant }

/// Structured reminder draft rendered inside a 1-tap **Confirmation Card**.
class AssistantReminderDraft {
  const AssistantReminderDraft({
    required this.title,
    required this.kind,
    required this.alertMode,
    required this.sticky,
    this.triggerAt,
    this.countdownOffset,
    this.scheduleRule,
    this.followUpNag,
    this.timezoneAnchor = TimezoneAnchor.wallClock,
    this.sourceTranscript = '',
    this.source = AssistantDraftSource.offlineQuickParser,
  });

  final String title;
  final ReminderKind kind;
  final AlertMode alertMode;
  final bool sticky;
  final DateTime? triggerAt;
  final Duration? countdownOffset;
  final ScheduleRule? scheduleRule;
  final FollowUpNagConfig? followUpNag;
  final TimezoneAnchor timezoneAnchor;
  final String sourceTranscript;
  final AssistantDraftSource source;

  AssistantReminderDraft copyWith({
    String? title,
    ReminderKind? kind,
    AlertMode? alertMode,
    bool? sticky,
    DateTime? triggerAt,
    Duration? countdownOffset,
    ScheduleRule? scheduleRule,
    FollowUpNagConfig? followUpNag,
    TimezoneAnchor? timezoneAnchor,
    String? sourceTranscript,
    AssistantDraftSource? source,
  }) {
    return AssistantReminderDraft(
      title: title ?? this.title,
      kind: kind ?? this.kind,
      alertMode: alertMode ?? this.alertMode,
      sticky: sticky ?? this.sticky,
      triggerAt: triggerAt ?? this.triggerAt,
      countdownOffset: countdownOffset ?? this.countdownOffset,
      scheduleRule: scheduleRule ?? this.scheduleRule,
      followUpNag: followUpNag ?? this.followUpNag,
      timezoneAnchor: timezoneAnchor ?? this.timezoneAnchor,
      sourceTranscript: sourceTranscript ?? this.sourceTranscript,
      source: source ?? this.source,
    );
  }
}

/// Output of running [OfflineQuickParser] on a user prompt or voice transcript.
class OfflineParseResult {
  const OfflineParseResult({this.draft, this.hint});

  final AssistantReminderDraft? draft;
  final String? hint;

  bool get matched => draft != null;
}
