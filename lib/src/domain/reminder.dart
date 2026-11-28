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
  completed('completed');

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

/// Input bundle for creating or editing a one-shot exact-datetime [Reminder].
class OneShotReminderInput {
  const OneShotReminderInput({
    required this.title,
    this.notes,
    required this.triggerAt,
    this.alertMode = AlertMode.normal,
    this.sticky = false,
    this.followUpNagMinutes,
    this.followUpNagMaxCount = 10,
    this.timezoneAnchor = TimezoneAnchor.wallClock,
  });

  final String title;
  final String? notes;
  final DateTime triggerAt;
  final AlertMode alertMode;
  final bool sticky;
  final int? followUpNagMinutes;
  final int followUpNagMaxCount;
  final TimezoneAnchor timezoneAnchor;
}

/// Input bundle for creating or editing a relative [Countdown] [Reminder].
class CountdownReminderInput {
  const CountdownReminderInput({
    required this.title,
    this.notes,
    required this.offset,
    this.alertMode = AlertMode.normal,
    this.sticky = false,
    this.followUpNagMinutes,
    this.followUpNagMaxCount = 10,
  });

  final String title;
  final String? notes;
  final Duration offset;
  final AlertMode alertMode;
  final bool sticky;
  final int? followUpNagMinutes;
  final int followUpNagMaxCount;
}

/// Input bundle for creating or editing a [Recurring Schedule] [Reminder].
class RecurringScheduleInput {
  const RecurringScheduleInput({
    required this.title,
    this.notes,
    required this.firstTriggerAt,
    required this.rule,
    this.alertMode = AlertMode.normal,
    this.sticky = false,
    this.followUpNagMinutes,
    this.followUpNagMaxCount = 10,
    this.timezoneAnchor = TimezoneAnchor.wallClock,
  });

  final String title;
  final String? notes;
  final DateTime firstTriggerAt;
  final ScheduleRule rule;
  final AlertMode alertMode;
  final bool sticky;
  final int? followUpNagMinutes;
  final int followUpNagMaxCount;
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
    this.followUpNagMinutes,
    this.followUpNagMaxCount = 10,
    this.nagsSentCount = 0,
    this.nextNagAt,
    this.alarmRinging = false,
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
  final int? followUpNagMinutes;
  final int followUpNagMaxCount;
  final int nagsSentCount;
  final DateTime? nextNagAt;
  final bool alarmRinging;
  final ScheduleRule? scheduleRule;
  final DateTime createdAt;
  final DateTime updatedAt;

  /// Effective next trigger timestamp accounting for an active snooze.
  DateTime get nextTriggerAt {
    if (state == ReminderState.snoozed && snoozedUntil != null) {
      return snoozedUntil!;
    }
    if (state == ReminderState.due && nextOccurrenceAt != null) {
      return nextOccurrenceAt!;
    }
    return scheduledAt;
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
    int? followUpNagMinutes,
    bool clearFollowUpNagMinutes = false,
    int? followUpNagMaxCount,
    int? nagsSentCount,
    DateTime? nextNagAt,
    bool clearNextNagAt = false,
    bool? alarmRinging,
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
      followUpNagMinutes: clearFollowUpNagMinutes
          ? null
          : (followUpNagMinutes ?? this.followUpNagMinutes),
      followUpNagMaxCount: followUpNagMaxCount ?? this.followUpNagMaxCount,
      nagsSentCount: nagsSentCount ?? this.nagsSentCount,
      nextNagAt: clearNextNagAt ? null : (nextNagAt ?? this.nextNagAt),
      alarmRinging: alarmRinging ?? this.alarmRinging,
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
      'follow_up_nag_minutes': followUpNagMinutes,
      'follow_up_nag_max_count': followUpNagMaxCount,
      'nags_sent_count': nagsSentCount,
      'next_nag_at': nextNagAt?.millisecondsSinceEpoch,
      'alarm_ringing': alarmRinging ? 1 : 0,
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
      followUpNagMinutes: map['follow_up_nag_minutes'] as int?,
      followUpNagMaxCount: (map['follow_up_nag_max_count'] as int?) ?? 10,
      nagsSentCount: (map['nags_sent_count'] as int?) ?? 0,
      nextNagAt: nextNagMillis == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(nextNagMillis),
      alarmRinging: ((map['alarm_ringing'] as int?) ?? 0) == 1,
      scheduleRule: scheduleRule,
      createdAt: DateTime.fromMillisecondsSinceEpoch(map['created_at']! as int),
      updatedAt: DateTime.fromMillisecondsSinceEpoch(map['updated_at']! as int),
    );
  }
}
