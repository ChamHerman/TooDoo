import 'schedule_rule.dart';

/// Shared helper to resolve an enum from its persisted storage key.
T enumByStorageKey<T>(
  List<T> values,
  String Function(T) storageKeyOf,
  String raw,
  String typeName,
) {
  return values.firstWhere(
    (value) => storageKeyOf(value) == raw,
    orElse: () => throw ArgumentError('Unknown $typeName: $raw'),
  );
}

/// Trigger type of a [Reminder].
enum ReminderKind {
  oneShotDatetime('one_shot_datetime'),
  countdown('countdown'),
  recurring('recurring');

  const ReminderKind(this.storageKey);

  final String storageKey;

  static ReminderKind fromStorageKey(String value) =>
      enumByStorageKey(values, (v) => v.storageKey, value, 'ReminderKind');
}

/// Lifecycle state of a [Reminder] matching GLOSSARY.md.
enum ReminderState {
  scheduled('scheduled'),
  due('due'),
  snoozed('snoozed'),
  completed('completed'),
  archived('archived'),
  deleted('deleted');

  const ReminderState(this.storageKey);

  final String storageKey;

  static ReminderState fromStorageKey(String value) =>
      enumByStorageKey(values, (v) => v.storageKey, value, 'ReminderState');
}

/// Delivery intensity when a [Reminder] triggers.
enum AlertMode {
  normal('normal'),
  alarm('alarm');

  const AlertMode(this.storageKey);

  final String storageKey;

  static AlertMode fromStorageKey(String value) =>
      enumByStorageKey(values, (v) => v.storageKey, value, 'AlertMode');
}

/// How trigger timestamps react when the device changes timezone.
enum TimezoneAnchor {
  wallClock('wall_clock'),
  utcInstant('utc_instant');

  const TimezoneAnchor(this.storageKey);

  final String storageKey;

  static TimezoneAnchor fromStorageKey(String value) =>
      enumByStorageKey(values, (v) => v.storageKey, value, 'TimezoneAnchor');
}

/// Bundled configuration for optional repeat-until-resolved [Follow-Up Nag]s.
class FollowUpNagConfig {
  const FollowUpNagConfig({required this.intervalMinutes, int? maxCount})
    : maxCount = maxCount ?? defaultMaxCount,
      isMaxCountDefaulted = maxCount == null;

  static const int defaultMaxCount = 10;

  final int intervalMinutes;
  final int maxCount;
  final bool isMaxCountDefaulted;

  /// Returns a resolved config using [fallbackMaxCount] when omitted.
  FollowUpNagConfig withDefaultMaxCount(int fallbackMaxCount) {
    if (!isMaxCountDefaulted) {
      return this;
    }
    return FollowUpNagConfig(
      intervalMinutes: intervalMinutes,
      maxCount: fallbackMaxCount,
    );
  }

  /// Validates that interval and max count are positive integers.
  void validate() {
    if (intervalMinutes < 1) {
      throw ArgumentError('Follow-Up Nag interval must be at least 1 minute');
    }
    if (maxCount < 1) {
      throw ArgumentError('Follow-Up Nag max count must be at least 1');
    }
  }
}

/// Input bundle for creating or editing a one-shot exact-datetime [Reminder].
class OneShotReminderInput {
  const OneShotReminderInput({
    required this.title,
    this.notes,
    required this.triggerAt,
    this.alertMode,
    this.sticky,
    this.followUpNag,
    this.timezoneAnchor = TimezoneAnchor.wallClock,
  });

  final String title;
  final String? notes;
  final DateTime triggerAt;
  final AlertMode? alertMode;
  final bool? sticky;
  final FollowUpNagConfig? followUpNag;
  final TimezoneAnchor timezoneAnchor;
}

/// Input bundle for creating or editing a relative [Countdown] [Reminder].
class CountdownReminderInput {
  const CountdownReminderInput({
    required this.title,
    this.notes,
    required this.offset,
    this.alertMode,
    this.sticky,
    this.followUpNag,
  });

  final String title;
  final String? notes;
  final Duration offset;
  final AlertMode? alertMode;
  final bool? sticky;
  final FollowUpNagConfig? followUpNag;
}

/// Input bundle for creating or editing a [Recurring Schedule] [Reminder].
class RecurringScheduleInput {
  const RecurringScheduleInput({
    required this.title,
    this.notes,
    required this.firstTriggerAt,
    required this.rule,
    this.alertMode,
    this.sticky,
    this.followUpNag,
    this.timezoneAnchor = TimezoneAnchor.wallClock,
  });

  final String title;
  final String? notes;
  final DateTime firstTriggerAt;
  final ScheduleRule rule;
  final AlertMode? alertMode;
  final bool? sticky;
  final FollowUpNagConfig? followUpNag;
  final TimezoneAnchor timezoneAnchor;
}

/// Core domain record representing a user-defined prompt and trigger rule.
class Reminder {
  const Reminder({
    required this.id,
    required this.title,
    this.notes,
    required this.kind,
    required this.state,
    required this.alertMode,
    required this.sticky,
    required this.scheduledAt,
    this.nextOccurrenceAt,
    this.snoozedUntil,
    this.timezoneAnchor = TimezoneAnchor.wallClock,
    this.utcOffsetMinutes = 0,
    this.missedCount = 0,
    this.followUpNag,
    this.nagsSentCount = 0,
    this.nextNagAt,
    this.alarmRinging = false,
    this.deletedAt,
    this.preDeleteState,
    this.scheduleRule,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String title;
  final String? notes;
  final ReminderKind kind;
  final ReminderState state;
  final AlertMode alertMode;
  final bool sticky;
  final DateTime scheduledAt;
  final DateTime? nextOccurrenceAt;
  final DateTime? snoozedUntil;
  final TimezoneAnchor timezoneAnchor;
  final int utcOffsetMinutes;
  final int missedCount;
  final FollowUpNagConfig? followUpNag;
  final int nagsSentCount;
  final DateTime? nextNagAt;
  final bool alarmRinging;
  final DateTime? deletedAt;
  final ReminderState? preDeleteState;
  final ScheduleRule? scheduleRule;
  final DateTime createdAt;
  final DateTime updatedAt;

  static const int trashRetentionDays = 7;

  /// Effective next trigger timestamp accounting for an active snooze or nag.
  DateTime get nextTriggerAt {
    if (state == ReminderState.snoozed && snoozedUntil != null) {
      return snoozedUntil!;
    }
    if (state == ReminderState.due) {
      if (nextOccurrenceAt != null && nextNagAt != null) {
        return nextNagAt!.isBefore(nextOccurrenceAt!)
            ? nextNagAt!
            : nextOccurrenceAt!;
      }
      return nextOccurrenceAt ?? nextNagAt ?? scheduledAt;
    }
    return scheduledAt;
  }

  /// Remaining whole days before permanent deletion when in [ReminderState.deleted].
  int trashDaysRemaining(DateTime now) {
    final deleted = deletedAt ?? updatedAt;
    final elapsedDays = now
        .difference(deleted)
        .inDays
        .clamp(0, trashRetentionDays);
    return trashRetentionDays - elapsedDays;
  }

  /// Returns a copy with specified fields updated.
  Reminder copyWith({
    String? title,
    String? notes,
    bool clearNotes = false,
    ReminderKind? kind,
    ReminderState? state,
    AlertMode? alertMode,
    bool? sticky,
    DateTime? scheduledAt,
    DateTime? nextOccurrenceAt,
    bool clearNextOccurrenceAt = false,
    DateTime? snoozedUntil,
    bool clearSnoozedUntil = false,
    TimezoneAnchor? timezoneAnchor,
    int? utcOffsetMinutes,
    int? missedCount,
    FollowUpNagConfig? followUpNag,
    bool clearFollowUpNag = false,
    int? nagsSentCount,
    DateTime? nextNagAt,
    bool clearNextNagAt = false,
    bool? alarmRinging,
    DateTime? deletedAt,
    bool clearDeletedAt = false,
    ReminderState? preDeleteState,
    bool clearPreDeleteState = false,
    ScheduleRule? scheduleRule,
    bool clearScheduleRule = false,
    DateTime? updatedAt,
  }) {
    return Reminder(
      id: id,
      title: title ?? this.title,
      notes: clearNotes ? null : (notes ?? this.notes),
      kind: kind ?? this.kind,
      state: state ?? this.state,
      alertMode: alertMode ?? this.alertMode,
      sticky: sticky ?? this.sticky,
      scheduledAt: scheduledAt ?? this.scheduledAt,
      nextOccurrenceAt: clearNextOccurrenceAt
          ? null
          : (nextOccurrenceAt ?? this.nextOccurrenceAt),
      snoozedUntil: clearSnoozedUntil
          ? null
          : (snoozedUntil ?? this.snoozedUntil),
      timezoneAnchor: timezoneAnchor ?? this.timezoneAnchor,
      utcOffsetMinutes: utcOffsetMinutes ?? this.utcOffsetMinutes,
      missedCount: missedCount ?? this.missedCount,
      followUpNag: clearFollowUpNag ? null : (followUpNag ?? this.followUpNag),
      nagsSentCount: nagsSentCount ?? this.nagsSentCount,
      nextNagAt: clearNextNagAt ? null : (nextNagAt ?? this.nextNagAt),
      alarmRinging: alarmRinging ?? this.alarmRinging,
      deletedAt: clearDeletedAt ? null : (deletedAt ?? this.deletedAt),
      preDeleteState: clearPreDeleteState
          ? null
          : (preDeleteState ?? this.preDeleteState),
      scheduleRule: clearScheduleRule
          ? null
          : (scheduleRule ?? this.scheduleRule),
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  /// Serializes this [Reminder] into a SQLite row map.
  Map<String, Object?> toSqlMap() {
    return {
      'id': id,
      'title': title,
      'notes': notes,
      'kind': kind.storageKey,
      'state': state.storageKey,
      'alert_mode': alertMode.storageKey,
      'sticky': sticky ? 1 : 0,
      'scheduled_at': scheduledAt.millisecondsSinceEpoch,
      'next_occurrence_at': nextOccurrenceAt?.millisecondsSinceEpoch,
      'snoozed_until': snoozedUntil?.millisecondsSinceEpoch,
      'timezone_anchor': timezoneAnchor.storageKey,
      'utc_offset_minutes': utcOffsetMinutes,
      'missed_count': missedCount,
      'follow_up_nag_minutes': followUpNag?.intervalMinutes,
      'follow_up_nag_max_count':
          followUpNag?.maxCount ?? FollowUpNagConfig.defaultMaxCount,
      'nags_sent_count': nagsSentCount,
      'next_nag_at': nextNagAt?.millisecondsSinceEpoch,
      'alarm_ringing': alarmRinging ? 1 : 0,
      'deleted_at': deletedAt?.millisecondsSinceEpoch,
      'pre_delete_state': preDeleteState?.storageKey,
      'created_at': createdAt.millisecondsSinceEpoch,
      'updated_at': updatedAt.millisecondsSinceEpoch,
    };
  }

  /// Reconstructs a [Reminder] from a SQLite row map plus optional [scheduleRule].
  factory Reminder.fromSqlMap(
    Map<String, Object?> map, {
    ScheduleRule? scheduleRule,
  }) {
    final nextOccMillis = map['next_occurrence_at'] as int?;
    final snoozedMillis = map['snoozed_until'] as int?;
    final nextNagMillis = map['next_nag_at'] as int?;
    final deletedMillis = map['deleted_at'] as int?;
    final rawPreDelete = map['pre_delete_state'] as String?;
    final nagMinutes = map['follow_up_nag_minutes'] as int?;
    final nagMax =
        (map['follow_up_nag_max_count'] as int?) ??
        FollowUpNagConfig.defaultMaxCount;
    final rawAnchor = map['timezone_anchor'] as String?;

    return Reminder(
      id: map['id']! as String,
      title: map['title']! as String,
      notes: map['notes'] as String?,
      kind: ReminderKind.fromStorageKey(map['kind']! as String),
      state: ReminderState.fromStorageKey(map['state']! as String),
      alertMode: AlertMode.fromStorageKey(map['alert_mode']! as String),
      sticky: (map['sticky']! as int) == 1,
      scheduledAt: DateTime.fromMillisecondsSinceEpoch(
        map['scheduled_at']! as int,
      ),
      nextOccurrenceAt: nextOccMillis == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(nextOccMillis),
      snoozedUntil: snoozedMillis == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(snoozedMillis),
      timezoneAnchor: rawAnchor == null
          ? TimezoneAnchor.wallClock
          : TimezoneAnchor.fromStorageKey(rawAnchor),
      utcOffsetMinutes: (map['utc_offset_minutes'] as int?) ?? 0,
      missedCount: (map['missed_count'] as int?) ?? 0,
      followUpNag: nagMinutes == null
          ? null
          : FollowUpNagConfig(intervalMinutes: nagMinutes, maxCount: nagMax),
      nagsSentCount: (map['nags_sent_count'] as int?) ?? 0,
      nextNagAt: nextNagMillis == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(nextNagMillis),
      alarmRinging: ((map['alarm_ringing'] as int?) ?? 0) == 1,
      deletedAt: deletedMillis == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(deletedMillis),
      preDeleteState: rawPreDelete == null
          ? null
          : ReminderState.fromStorageKey(rawPreDelete),
      scheduleRule: scheduleRule,
      createdAt: DateTime.fromMillisecondsSinceEpoch(map['created_at']! as int),
      updatedAt: DateTime.fromMillisecondsSinceEpoch(map['updated_at']! as int),
    );
  }
}
