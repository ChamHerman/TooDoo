import 'dart:convert';

import '../domain/app_preferences.dart';
import '../domain/quiet_hours.dart';
import '../domain/reminder.dart';
import '../domain/schedule_rule.dart';

/// Raised when importing a malformed, incompatible, or invalid JSON backup.
class BackupValidationException implements Exception {
  const BackupValidationException(this.message);

  final String message;

  @override
  String toString() => 'BackupValidationException: $message';
}

/// Validated domain snapshot parsed from a versioned JSON backup.
class BackupSnapshot {
  const BackupSnapshot({
    required this.schemaVersion,
    required this.exportedAt,
    required this.reminders,
    required this.occurrences,
    required this.quietHours,
    required this.preferences,
  });

  final int schemaVersion;
  final DateTime exportedAt;
  final List<Reminder> reminders;
  final List<Occurrence> occurrences;
  final QuietHoursConfig quietHours;
  final AppPreferences preferences;
}

/// Pure Dart serializer/validator for non-secret local SQLite JSON backups.
class BackupService {
  const BackupService();

  static const int currentSchemaVersion = 1;

  /// Encodes all local scheduling entities and non-secret preferences to JSON.
  String encodeBackup({
    required List<Reminder> reminders,
    required List<Occurrence> occurrences,
    required QuietHoursConfig quietHours,
    required AppPreferences preferences,
    required DateTime exportedAt,
  }) {
    final serializedReminders = <Map<String, Object?>>[];
    final serializedRules = <Map<String, Object?>>[];

    for (final reminder in reminders) {
      serializedReminders.add(reminder.toSqlMap());
      final rule = reminder.scheduleRule;
      if (rule != null) {
        serializedRules.add(rule.toSqlMap(reminder.id));
      }
    }

    final payload = {
      'schemaVersion': currentSchemaVersion,
      'exportedAt': exportedAt.millisecondsSinceEpoch,
      'reminders': serializedReminders,
      'scheduleRules': serializedRules,
      'occurrences': occurrences.map((o) => o.toSqlMap()).toList(),
      'quietHours': quietHours.toJsonMap(),
      'preferences': preferences.toJsonMap(),
    };
    return const JsonEncoder.withIndent('  ').convert(payload);
  }

  /// Parses and validates [rawJson] completely before touching SQLite.
  BackupSnapshot decodeAndValidate(String rawJson) {
    final dynamic decoded;
    try {
      decoded = jsonDecode(rawJson);
    } on FormatException catch (err) {
      throw BackupValidationException('Invalid JSON syntax: ${err.message}');
    }
    if (decoded is! Map<String, dynamic>) {
      throw const BackupValidationException(
        'Backup root must be a JSON object',
      );
    }

    final schemaVersion = _requireInt(decoded, 'schemaVersion');
    if (schemaVersion != currentSchemaVersion) {
      throw BackupValidationException(
        'Unsupported backup schemaVersion: $schemaVersion '
        '(expected $currentSchemaVersion)',
      );
    }

    final exportedAtMillis = _requireInt(decoded, 'exportedAt');
    final remindersRaw = _requireObjectList(decoded, 'reminders');
    final rulesRaw = _requireObjectList(decoded, 'scheduleRules');
    final occurrencesRaw = _requireObjectList(decoded, 'occurrences');
    final quietHoursRaw = _requireObject(decoded, 'quietHours');
    final preferencesRaw = _requireObject(decoded, 'preferences');

    try {
      final rulesByReminderId = <String, ScheduleRule>{};
      for (final ruleMap in rulesRaw) {
        final reminderId = _requireString(ruleMap, 'reminder_id');
        if (rulesByReminderId.containsKey(reminderId)) {
          throw BackupValidationException(
            'Duplicate scheduleRule for reminder_id: $reminderId',
          );
        }
        final rule = ScheduleRule.fromSqlMap(ruleMap);
        ScheduleCalculator.validateRule(rule);
        rulesByReminderId[reminderId] = rule;
      }

      final reminders = <Reminder>[];
      final reminderIds = <String>{};
      for (final reminderMap in remindersRaw) {
        final id = _requireString(reminderMap, 'id');
        if (!reminderIds.add(id)) {
          throw BackupValidationException('Duplicate reminder id: $id');
        }
        final rule = rulesByReminderId[id];
        final reminder = Reminder.fromSqlMap(reminderMap, scheduleRule: rule);
        if (reminder.kind == ReminderKind.recurring && rule == null) {
          throw BackupValidationException(
            'Recurring reminder $id is missing its scheduleRule',
          );
        }
        reminder.followUpNag?.validate();
        reminders.add(reminder);
      }

      for (final ruleReminderId in rulesByReminderId.keys) {
        if (!reminderIds.contains(ruleReminderId)) {
          throw BackupValidationException(
            'Orphan scheduleRule references unknown reminder_id: $ruleReminderId',
          );
        }
      }

      final occurrences = <Occurrence>[];
      final occurrenceIds = <String>{};
      for (final occMap in occurrencesRaw) {
        final occ = Occurrence.fromSqlMap(occMap);
        if (!occurrenceIds.add(occ.id)) {
          throw BackupValidationException('Duplicate occurrence id: ${occ.id}');
        }
        if (!reminderIds.contains(occ.reminderId)) {
          throw BackupValidationException(
            'Orphan occurrence references unknown reminder_id: ${occ.reminderId}',
          );
        }
        occurrences.add(occ);
      }

      final quietHours = _decodeQuietHours(quietHoursRaw);
      final preferences = _decodePreferences(preferencesRaw);

      return BackupSnapshot(
        schemaVersion: schemaVersion,
        exportedAt: DateTime.fromMillisecondsSinceEpoch(exportedAtMillis),
        reminders: reminders,
        occurrences: occurrences,
        quietHours: quietHours,
        preferences: preferences,
      );
    } on BackupValidationException {
      rethrow;
    } on Object catch (err) {
      throw BackupValidationException('Malformed backup record: $err');
    }
  }

  QuietHoursConfig _decodeQuietHours(Map<String, Object?> map) {
    final start = _requireInt(map, 'startMinutes');
    final end = _requireInt(map, 'endMinutes');
    if (start < 0 || start >= 24 * 60 || end < 0 || end >= 24 * 60) {
      throw const BackupValidationException(
        'Quiet Hours minutes out of valid [0, 1439] range',
      );
    }
    return QuietHoursConfig(
      enabled: _requireBool(map, 'enabled'),
      startMinutes: start,
      endMinutes: end,
      alarmBehavior: QuietAlarmBehavior.fromStorageKey(
        _requireString(map, 'alarmBehavior'),
      ),
      normalAndNagBehavior: QuietNormalAndNagBehavior.fromStorageKey(
        _requireString(map, 'normalAndNagBehavior'),
      ),
    );
  }

  AppPreferences _decodePreferences(Map<String, Object?> map) {
    final prefs = AppPreferences(
      palette: RetroPalette.fromStorageKey(_requireString(map, 'palette')),
      defaultAlertMode: AlertMode.fromStorageKey(
        _requireString(map, 'defaultAlertMode'),
      ),
      defaultStickyForNormal: _requireBool(map, 'defaultStickyForNormal'),
      defaultStickyForAlarm: _requireBool(map, 'defaultStickyForAlarm'),
      defaultFollowUpNagMaxCount: _requireInt(
        map,
        'defaultFollowUpNagMaxCount',
      ),
      selectedChime: BuiltInChime.fromStorageKey(
        _requireString(map, 'selectedChime'),
      ),
      vibrationOnly: _requireBool(map, 'vibrationOnly'),
      maskLockScreen: _requireBool(map, 'maskLockScreen'),
    );
    prefs.validate();
    return prefs;
  }

  static int _requireInt(Map<String, Object?> map, String key) {
    final value = map[key];
    if (value is! int) {
      throw BackupValidationException('Expected integer "$key"');
    }
    return value;
  }

  static String _requireString(Map<String, Object?> map, String key) {
    final value = map[key];
    if (value is! String || value.isEmpty) {
      throw BackupValidationException('Expected non-empty string "$key"');
    }
    return value;
  }

  static bool _requireBool(Map<String, Object?> map, String key) {
    final value = map[key];
    if (value is! bool) {
      throw BackupValidationException('Expected boolean "$key"');
    }
    return value;
  }

  static Map<String, Object?> _requireObject(
    Map<String, Object?> map,
    String key,
  ) {
    final value = map[key];
    if (value is! Map<String, dynamic>) {
      throw BackupValidationException('Expected object "$key"');
    }
    return value.cast<String, Object?>();
  }

  static List<Map<String, Object?>> _requireObjectList(
    Map<String, Object?> map,
    String key,
  ) {
    final value = map[key];
    if (value is! List) {
      throw BackupValidationException('Expected array "$key"');
    }
    final result = <Map<String, Object?>>[];
    for (final item in value) {
      if (item is! Map<String, dynamic>) {
        throw BackupValidationException(
          'Expected object items in array "$key"',
        );
      }
      result.add(item.cast<String, Object?>());
    }
    return result;
  }
}
