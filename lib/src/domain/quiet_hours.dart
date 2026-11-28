import 'reminder.dart';

/// How [Alarm] triggers behave when firing inside active [Quiet Hours].
enum QuietAlarmBehavior {
  downgradeToSilent('downgrade_to_silent'),
  ringNormally('ring_normally');

  const QuietAlarmBehavior(this.storageKey);

  final String storageKey;

  static QuietAlarmBehavior fromStorageKey(String raw) =>
      enumByStorageKey(values, (v) => v.storageKey, raw, 'QuietAlarmBehavior');
}

/// How [Normal] reminders and [Follow-Up Nag]s behave inside active [Quiet Hours].
enum QuietNormalAndNagBehavior {
  postSilentlyAndPauseNags('post_silently_and_pause_nags'),
  deferToEnd('defer_to_end'),
  skip('skip');

  const QuietNormalAndNagBehavior(this.storageKey);

  final String storageKey;

  static QuietNormalAndNagBehavior fromStorageKey(String raw) =>
      enumByStorageKey(
        values,
        (v) => v.storageKey,
        raw,
        'QuietNormalAndNagBehavior',
      );
}

/// Global overnight/daily alert suppression policy.
class QuietHoursConfig {
  const QuietHoursConfig({
    this.enabled = false,
    this.startMinutes = 23 * 60,
    this.endMinutes = 7 * 60 + 30,
    this.alarmBehavior = QuietAlarmBehavior.downgradeToSilent,
    this.normalAndNagBehavior =
        QuietNormalAndNagBehavior.postSilentlyAndPauseNags,
  });

  final bool enabled;
  final int startMinutes;
  final int endMinutes;
  final QuietAlarmBehavior alarmBehavior;
  final QuietNormalAndNagBehavior normalAndNagBehavior;

  /// True when [Quiet Hours] are enabled and [instant] lies inside `[start, end)`.
  bool isActiveAt(DateTime instant) {
    if (!enabled || startMinutes == endMinutes) {
      return false;
    }
    final minute = (instant.hour * 60) + instant.minute;
    if (startMinutes < endMinutes) {
      return minute >= startMinutes && minute < endMinutes;
    }
    return minute >= startMinutes || minute < endMinutes;
  }

  /// Returns the next timestamp when the active [Quiet Hours] window ends.
  DateTime nextEndAfter(DateTime instant) {
    final endHour = endMinutes ~/ 60;
    final endMinute = endMinutes % 60;
    final sameDayEnd = _buildAt(instant, 0, endHour, endMinute);
    if (sameDayEnd.isAfter(instant)) {
      return sameDayEnd;
    }
    return _buildAt(instant, 1, endHour, endMinute);
  }

  DateTime _buildAt(DateTime base, int dayOffset, int hour, int minute) {
    return base.isUtc
        ? DateTime.utc(
            base.year,
            base.month,
            base.day + dayOffset,
            hour,
            minute,
          )
        : DateTime(base.year, base.month, base.day + dayOffset, hour, minute);
  }

  QuietHoursConfig copyWith({
    bool? enabled,
    int? startMinutes,
    int? endMinutes,
    QuietAlarmBehavior? alarmBehavior,
    QuietNormalAndNagBehavior? normalAndNagBehavior,
  }) {
    return QuietHoursConfig(
      enabled: enabled ?? this.enabled,
      startMinutes: startMinutes ?? this.startMinutes,
      endMinutes: endMinutes ?? this.endMinutes,
      alarmBehavior: alarmBehavior ?? this.alarmBehavior,
      normalAndNagBehavior: normalAndNagBehavior ?? this.normalAndNagBehavior,
    );
  }

  Map<String, Object?> toSqlMap() {
    return {
      'id': 1,
      'enabled': enabled ? 1 : 0,
      'start_minutes': startMinutes,
      'end_minutes': endMinutes,
      'alarm_behavior': alarmBehavior.storageKey,
      'normal_and_nag_behavior': normalAndNagBehavior.storageKey,
    };
  }

  /// Serializes [QuietHoursConfig] for versioned JSON backups.
  Map<String, Object?> toJsonMap() {
    return {
      'enabled': enabled,
      'startMinutes': startMinutes,
      'endMinutes': endMinutes,
      'alarmBehavior': alarmBehavior.storageKey,
      'normalAndNagBehavior': normalAndNagBehavior.storageKey,
    };
  }

  factory QuietHoursConfig.fromSqlMap(Map<String, Object?> map) {
    return QuietHoursConfig(
      enabled: (map['enabled']! as int) == 1,
      startMinutes: map['start_minutes']! as int,
      endMinutes: map['end_minutes']! as int,
      alarmBehavior: QuietAlarmBehavior.fromStorageKey(
        map['alarm_behavior']! as String,
      ),
      normalAndNagBehavior: QuietNormalAndNagBehavior.fromStorageKey(
        map['normal_and_nag_behavior']! as String,
      ),
    );
  }
}
