import 'app_preferences.dart';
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
    this.hasExplicitSticky = false,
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
  final bool hasExplicitSticky;
  final AssistantDraftSource source;

  /// Canonical hour/minute breakdown used when populating form controls.
  ({int value, bool usesHours}) countdownDisplayParts() {
    final mins = (countdownOffset?.inMinutes ?? 15).clamp(1, 10080);
    final usesHours = mins >= 60 && mins % 60 == 0;
    return (value: usesHours ? mins ~/ 60 : mins, usesHours: usesHours);
  }

  /// Resolves the initial `Alarm` vs `Normal` **Sticky** default when toggling mode.
  AssistantReminderDraft withAlertMode(
    AlertMode nextMode,
    AppPreferences preferences, {
    required bool preserveSticky,
  }) {
    return copyWith(
      alertMode: nextMode,
      sticky: preserveSticky ? sticky : preferences.defaultStickyFor(nextMode),
    );
  }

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
    bool? hasExplicitSticky,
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
      hasExplicitSticky: hasExplicitSticky ?? this.hasExplicitSticky,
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
