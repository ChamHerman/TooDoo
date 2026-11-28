import 'reminder.dart';

/// Time unit for a [ScheduleRule].
enum IntervalUnit {
  minutes('minutes', 'M'),
  hours('hours', 'H'),
  days('days', 'D'),
  weeks('weeks', 'W'),
  months('months', 'MO');

  const IntervalUnit(this.storageKey, this.shortCode);

  final String storageKey;
  final String shortCode;

  static IntervalUnit fromStorageKey(String raw) =>
      enumByStorageKey(values, (v) => v.storageKey, raw, 'IntervalUnit');
}

/// Determines how a [Recurring Schedule] computes its next [Occurrence].
enum AnchorMode {
  fixedClock('fixed_clock'),
  afterCompletion('after_completion');

  const AnchorMode(this.storageKey);

  final String storageKey;

  static AnchorMode fromStorageKey(String raw) =>
      enumByStorageKey(values, (v) => v.storageKey, raw, 'AnchorMode');
}

/// Resolution status recorded on a completed [Occurrence].
enum OccurrenceResolution {
  completed('completed');

  const OccurrenceResolution(this.storageKey);

  final String storageKey;

  static OccurrenceResolution fromStorageKey(String raw) => enumByStorageKey(
    values,
    (v) => v.storageKey,
    raw,
    'OccurrenceResolution',
  );
}

/// Bitmask helpers matching [DateTime.weekday] (`1 = Mon` .. `7 = Sun`).
abstract final class WeekdayMask {
  static const int monday = 1 << 0;
  static const int tuesday = 1 << 1;
  static const int wednesday = 1 << 2;
  static const int thursday = 1 << 3;
  static const int friday = 1 << 4;
  static const int saturday = 1 << 5;
  static const int sunday = 1 << 6;
  static const int weekdays = monday | tuesday | wednesday | thursday | friday;
  static const int all = 0x7F;

  static bool allowsWeekday(int? mask, int weekday) {
    if (mask == null) {
      return true;
    }
    return (mask & (1 << (weekday - 1))) != 0;
  }
}

/// Formats minutes since midnight as `HH:MM`.
String formatMinutesOfDay(int totalMinutes) {
  final hour = (totalMinutes ~/ 60).toString().padLeft(2, '0');
  final minute = (totalMinutes % 60).toString().padLeft(2, '0');
  return '$hour:$minute';
}

/// Repeat configuration for a recurring [Reminder].
class ScheduleRule {
  const ScheduleRule({
    required this.intervalValue,
    required this.intervalUnit,
    this.anchorMode = AnchorMode.fixedClock,
    this.activeHoursStartMinutes,
    this.activeHoursEndMinutes,
    this.weekdaysMask,
    this.endAt,
    this.maxOccurrences,
    this.issuedOccurrences = 0,
  });

  final int intervalValue;
  final IntervalUnit intervalUnit;
  final AnchorMode anchorMode;
  final int? activeHoursStartMinutes;
  final int? activeHoursEndMinutes;
  final int? weekdaysMask;
  final DateTime? endAt;
  final int? maxOccurrences;
  final int issuedOccurrences;

  /// True when sub-5-minute intervals require a battery/cadence warning.
  bool get requiresShortIntervalWarning =>
      intervalUnit == IntervalUnit.minutes && intervalValue < 5;

  /// True when an optional daily Active Hours window is configured.
  bool get hasActiveHours =>
      activeHoursStartMinutes != null && activeHoursEndMinutes != null;

  /// Compact retro badge label such as `EVERY 30M` or `EVERY 2H`.
  String formatIntervalBadge() =>
      'EVERY $intervalValue${intervalUnit.shortCode}';

  /// Formatted daily active hours label (`08:00-22:00`), or null if unset.
  String? formatActiveHoursLabel() {
    if (!hasActiveHours) {
      return null;
    }
    return '${formatMinutesOfDay(activeHoursStartMinutes!)}-'
        '${formatMinutesOfDay(activeHoursEndMinutes!)}';
  }

  ScheduleRule copyWith({
    DateTime? endAt,
    bool clearEndAt = false,
    int? issuedOccurrences,
  }) {
    return ScheduleRule(
      intervalValue: intervalValue,
      intervalUnit: intervalUnit,
      anchorMode: anchorMode,
      activeHoursStartMinutes: activeHoursStartMinutes,
      activeHoursEndMinutes: activeHoursEndMinutes,
      weekdaysMask: weekdaysMask,
      endAt: clearEndAt ? null : (endAt ?? this.endAt),
      maxOccurrences: maxOccurrences,
      issuedOccurrences: issuedOccurrences ?? this.issuedOccurrences,
    );
  }

  Map<String, Object?> toSqlMap(String reminderId) {
    return {
      'reminder_id': reminderId,
      'interval_value': intervalValue,
      'interval_unit': intervalUnit.storageKey,
      'anchor_mode': anchorMode.storageKey,
      'active_hours_start': activeHoursStartMinutes,
      'active_hours_end': activeHoursEndMinutes,
      'weekdays_mask': weekdaysMask,
      'end_at': endAt?.millisecondsSinceEpoch,
      'max_occurrences': maxOccurrences,
      'issued_occurrences': issuedOccurrences,
    };
  }

  factory ScheduleRule.fromSqlMap(Map<String, Object?> map) {
    final endMillis = map['end_at'] as int?;
    return ScheduleRule(
      intervalValue: map['interval_value']! as int,
      intervalUnit: IntervalUnit.fromStorageKey(
        map['interval_unit']! as String,
      ),
      anchorMode: AnchorMode.fromStorageKey(map['anchor_mode']! as String),
      activeHoursStartMinutes: map['active_hours_start'] as int?,
      activeHoursEndMinutes: map['active_hours_end'] as int?,
      weekdaysMask: map['weekdays_mask'] as int?,
      endAt: endMillis == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(endMillis),
      maxOccurrences: map['max_occurrences'] as int?,
      issuedOccurrences: (map['issued_occurrences'] as int?) ?? 0,
    );
  }
}

/// A single scheduled Occurrence of a Recurring Schedule.
class Occurrence {
  const Occurrence({
    required this.id,
    required this.reminderId,
    required this.scheduledFor,
    required this.firedAt,
    this.resolvedAt,
    this.resolution,
    this.missedCount = 1,
  });

  final String id;
  final String reminderId;
  final DateTime scheduledFor;
  final DateTime firedAt;
  final DateTime? resolvedAt;
  final OccurrenceResolution? resolution;
  final int missedCount;

  Occurrence copyWith({
    DateTime? resolvedAt,
    OccurrenceResolution? resolution,
    int? missedCount,
  }) {
    return Occurrence(
      id: id,
      reminderId: reminderId,
      scheduledFor: scheduledFor,
      firedAt: firedAt,
      resolvedAt: resolvedAt ?? this.resolvedAt,
      resolution: resolution ?? this.resolution,
      missedCount: missedCount ?? this.missedCount,
    );
  }

  Map<String, Object?> toSqlMap() {
    return {
      'id': id,
      'reminder_id': reminderId,
      'scheduled_for': scheduledFor.millisecondsSinceEpoch,
      'fired_at': firedAt.millisecondsSinceEpoch,
      'resolved_at': resolvedAt?.millisecondsSinceEpoch,
      'resolution': resolution?.storageKey,
      'missed_count': missedCount,
    };
  }

  factory Occurrence.fromSqlMap(Map<String, Object?> map) {
    final resolvedMillis = map['resolved_at'] as int?;
    final rawResolution = map['resolution'] as String?;
    return Occurrence(
      id: map['id']! as String,
      reminderId: map['reminder_id']! as String,
      scheduledFor: DateTime.fromMillisecondsSinceEpoch(
        map['scheduled_for']! as int,
      ),
      firedAt: DateTime.fromMillisecondsSinceEpoch(map['fired_at']! as int),
      resolvedAt: resolvedMillis == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(resolvedMillis),
      resolution: rawResolution == null
          ? null
          : OccurrenceResolution.fromStorageKey(rawResolution),
      missedCount: (map['missed_count'] as int?) ?? 1,
    );
  }
}

/// Pure calculator for [Recurring Schedule] next trigger computation.
abstract final class ScheduleCalculator {
  /// Validates [rule] invariants before persisting.
  static void validateRule(ScheduleRule rule) {
    if (rule.intervalValue < 1) {
      throw ArgumentError('Interval value must be at least 1');
    }
    if (rule.issuedOccurrences < 0) {
      throw ArgumentError('Issued occurrences cannot be negative');
    }
    final hasStart = rule.activeHoursStartMinutes != null;
    final hasEnd = rule.activeHoursEndMinutes != null;
    if (hasStart != hasEnd) {
      throw ArgumentError('Active Hours start and end must both be set');
    }
    if (hasStart && hasEnd) {
      final start = rule.activeHoursStartMinutes!;
      final end = rule.activeHoursEndMinutes!;
      if (start < 0 || start >= 24 * 60 || end < 0 || end >= 24 * 60) {
        throw ArgumentError('Active Hours minutes must be within [0, 1439]');
      }
    }
    if (rule.weekdaysMask != null &&
        (rule.weekdaysMask! & WeekdayMask.all) == 0) {
      throw ArgumentError('At least one weekday must be enabled');
    }
    if (rule.maxOccurrences != null && rule.maxOccurrences! < 1) {
      throw ArgumentError('Max occurrences must be at least 1');
    }
  }

  /// Aligns [initial] to satisfy [rule.hasActiveHours] and [rule.weekdaysMask].
  static DateTime? alignInitialTrigger(DateTime initial, ScheduleRule rule) {
    final aligned = _advanceIntoActiveWindow(initial, rule);
    if (rule.endAt != null && aligned.isAfter(rule.endAt!)) {
      return null;
    }
    return aligned;
  }

  /// Computes the next trigger after [anchorTime], or null when bounds end.
  static DateTime? computeNextTrigger({
    required DateTime anchorTime,
    required ScheduleRule rule,
    required int totalIssuedCount,
  }) {
    if (rule.maxOccurrences != null &&
        totalIssuedCount >= rule.maxOccurrences!) {
      return null;
    }
    final stepped = _stepInterval(
      anchorTime,
      rule.intervalValue,
      rule.intervalUnit,
    );
    final aligned = _advanceIntoActiveWindow(stepped, rule);
    if (rule.endAt != null && aligned.isAfter(rule.endAt!)) {
      return null;
    }
    return aligned;
  }

  static DateTime _stepInterval(DateTime base, int value, IntervalUnit unit) {
    switch (unit) {
      case IntervalUnit.minutes:
        return base.add(Duration(minutes: value));
      case IntervalUnit.hours:
        return base.add(Duration(hours: value));
      case IntervalUnit.days:
        return _constructDateTime(
          base.isUtc,
          base.year,
          base.month,
          base.day + value,
          base.hour,
          base.minute,
        );
      case IntervalUnit.weeks:
        return _constructDateTime(
          base.isUtc,
          base.year,
          base.month,
          base.day + (value * 7),
          base.hour,
          base.minute,
        );
      case IntervalUnit.months:
        return _addMonthsClamped(base, value);
    }
  }

  static DateTime _addMonthsClamped(DateTime base, int monthsToAdd) {
    final totalMonths = (base.year * 12) + (base.month - 1) + monthsToAdd;
    final targetYear = totalMonths ~/ 12;
    final targetMonth = (totalMonths % 12) + 1;
    final lastDayOfMonth = DateTime(targetYear, targetMonth + 1, 0).day;
    final targetDay = base.day <= lastDayOfMonth ? base.day : lastDayOfMonth;
    return _constructDateTime(
      base.isUtc,
      targetYear,
      targetMonth,
      targetDay,
      base.hour,
      base.minute,
    );
  }

  static DateTime _advanceIntoActiveWindow(
    DateTime candidate,
    ScheduleRule rule,
  ) {
    var current = candidate;
    for (var guard = 0; guard < 3660; guard++) {
      if (!WeekdayMask.allowsWeekday(rule.weekdaysMask, current.weekday)) {
        final preservedMinute =
            rule.activeHoursStartMinutes ??
            (current.hour * 60 + current.minute);
        current = _dateAtMinuteOfDay(current, preservedMinute, dayOffset: 1);
        continue;
      }

      if (!rule.hasActiveHours) {
        return current;
      }

      final start = rule.activeHoursStartMinutes!;
      final end = rule.activeHoursEndMinutes!;
      final minuteOfDay = (current.hour * 60) + current.minute;

      if (start <= end) {
        if (minuteOfDay < start) {
          current = _dateAtMinuteOfDay(current, start);
          continue;
        }
        if (minuteOfDay > end) {
          current = _dateAtMinuteOfDay(current, start, dayOffset: 1);
          continue;
        }
        return current;
      } else {
        if (minuteOfDay > end && minuteOfDay < start) {
          current = _dateAtMinuteOfDay(current, start);
          continue;
        }
        return current;
      }
    }
    throw StateError('Unable to satisfy recurring window constraints');
  }

  static DateTime _dateAtMinuteOfDay(
    DateTime base,
    int minuteOfDay, {
    int dayOffset = 0,
  }) {
    return _constructDateTime(
      base.isUtc,
      base.year,
      base.month,
      base.day + dayOffset,
      minuteOfDay ~/ 60,
      minuteOfDay % 60,
    );
  }

  static DateTime _constructDateTime(
    bool isUtc,
    int year,
    int month,
    int day,
    int hour,
    int minute,
  ) {
    return isUtc
        ? DateTime.utc(year, month, day, hour, minute)
        : DateTime(year, month, day, hour, minute);
  }
}
