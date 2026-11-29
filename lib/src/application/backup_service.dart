import 'dart:convert';

import '../domain/app_preferences.dart';
import '../domain/byok_config.dart';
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
    this.byokConfig,
  });

  final int schemaVersion;
  final DateTime exportedAt;
  final List<Reminder> reminders;
  final List<Occurrence> occurrences;
  final QuietHoursConfig quietHours;
  final AppPreferences preferences;
  final ByokConfig? byokConfig;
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
    ByokConfig? byokConfig,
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
      if (byokConfig != null && byokConfig.hasAnyValue)
        'byokConfig': byokConfig.toJsonMap(),
    };
    return const JsonEncoder.withIndent('  ').convert(payload);
  }

  /// Parses and validates [rawJson] completely before touching SQLite.
  BackupSnapshot decodeAndValidate(String rawJson) {
    final decoded = _parseRootObject(rawJson);
    final schemaVersion = _requireInt(decoded, 'schemaVersion');
    if (schemaVersion != currentSchemaVersion) {
      throw BackupValidationException(
        'Unsupported backup schemaVersion: $schemaVersion '
        '(expected $currentSchemaVersion)',
      );
    }

    final exportedAtMillis = _requireInt(decoded, 'exportedAt');
    final rulesRaw = _requireObjectList(decoded, 'scheduleRules');
    final remindersRaw = _requireObjectList(decoded, 'reminders');
    final occurrencesRaw = _requireObjectList(decoded, 'occurrences');
    final quietHoursRaw = _requireObject(decoded, 'quietHours');
    final preferencesRaw = _requireObject(decoded, 'preferences');

    try {
      final rulesByReminderId = _decodeRules(rulesRaw);
      final reminders = _decodeReminders(remindersRaw, rulesByReminderId);
      final reminderIds = {for (final r in reminders) r.id};
      final occurrences = _decodeOccurrences(occurrencesRaw, reminderIds);
      final quietHours = _decodeQuietHours(quietHoursRaw);
      final preferences = _decodePreferences(preferencesRaw);
      ByokConfig? byokConfig;
      if (decoded.containsKey('byokConfig') && decoded['byokConfig'] != null) {
        final byokRaw = _requireObject(decoded, 'byokConfig');
        byokConfig = ByokConfig.fromJsonMap(byokRaw);
        if (byokConfig.baseUrl.isNotEmpty) {
          final assessment = EndpointUrlPolicy.evaluate(byokConfig.baseUrl);
          if (!assessment.allowed) {
            throw BackupValidationException(
              assessment.reason ?? 'Disallowed BYOK endpoint URL in backup',
            );
          }
        }
      }

      return BackupSnapshot(
        schemaVersion: schemaVersion,
        exportedAt: DateTime.fromMillisecondsSinceEpoch(exportedAtMillis),
        reminders: reminders,
        occurrences: occurrences,
        quietHours: quietHours,
        preferences: preferences,
        byokConfig: byokConfig,
      );
    } on BackupValidationException {
      rethrow;
    } on Object catch (err) {
      throw BackupValidationException('Malformed backup record: $err');
    }
  }

  Map<String, Object?> _parseRootObject(String rawJson) {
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
    return decoded.cast<String, Object?>();
  }

  Map<String, ScheduleRule> _decodeRules(List<Map<String, Object?>> rawRules) {
    final rulesByReminderId = <String, ScheduleRule>{};
    for (final ruleMap in rawRules) {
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
    return rulesByReminderId;
  }

  List<Reminder> _decodeReminders(
    List<Map<String, Object?>> rawReminders,
    Map<String, ScheduleRule> rulesByReminderId,
  ) {
    final reminders = <Reminder>[];
    final reminderIds = <String>{};

    for (final reminderMap in rawReminders) {
      final id = _requireString(reminderMap, 'id');
      if (!reminderIds.add(id)) {
        throw BackupValidationException('Duplicate reminder id: $id');
      }
      final rule = rulesByReminderId[id];
      final reminder = Reminder.fromSqlMap(reminderMap, scheduleRule: rule);
      _validateReminderInvariants(reminder);
      reminders.add(reminder);
    }

    for (final ruleReminderId in rulesByReminderId.keys) {
      if (!reminderIds.contains(ruleReminderId)) {
        throw BackupValidationException(
          'Orphan scheduleRule references unknown reminder_id: $ruleReminderId',
        );
      }
    }
    return reminders;
  }

  void _validateReminderInvariants(Reminder reminder) {
    if (reminder.title.trim().isEmpty) {
      throw BackupValidationException(
        'Reminder ${reminder.id} title must not be blank',
      );
    }
    if (reminder.kind == ReminderKind.recurring &&
        reminder.scheduleRule == null) {
      throw BackupValidationException(
        'Recurring reminder ${reminder.id} is missing its scheduleRule',
      );
    }
    if (reminder.kind != ReminderKind.recurring &&
        reminder.scheduleRule != null) {
      throw BackupValidationException(
        'Non-recurring reminder ${reminder.id} cannot attach a scheduleRule',
      );
    }
    if (reminder.state == ReminderState.snoozed &&
        reminder.snoozedUntil == null) {
      throw BackupValidationException(
        'Snoozed reminder ${reminder.id} must specify snoozed_until',
      );
    }
    if (reminder.state == ReminderState.deleted && reminder.deletedAt == null) {
      throw BackupValidationException(
        'Deleted reminder ${reminder.id} must specify deleted_at',
      );
    }
    if (reminder.missedCount < 0 || reminder.nagsSentCount < 0) {
      throw BackupValidationException(
        'Reminder ${reminder.id} counters cannot be negative',
      );
    }
    reminder.followUpNag?.validate();
  }

  List<Occurrence> _decodeOccurrences(
    List<Map<String, Object?>> rawOccurrences,
    Set<String> reminderIds,
  ) {
    final occurrences = <Occurrence>[];
    final occurrenceIds = <String>{};
    for (final occMap in rawOccurrences) {
      final occ = Occurrence.fromSqlMap(occMap);
      if (occ.id.trim().isEmpty) {
        throw const BackupValidationException(
          'Occurrence id must not be blank',
        );
      }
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
    return occurrences;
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
    if (value is! String || value.trim().isEmpty) {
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
