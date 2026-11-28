import 'package:sqflite/sqflite.dart';

import '../domain/quiet_hours.dart';
import '../domain/reminder.dart';
import '../domain/schedule_rule.dart';

/// Local SQLite repository for persisting [Reminder], [ScheduleRule],
/// [Occurrence], and global [QuietHoursConfig] records.
class SqliteReminderRepository {
  const SqliteReminderRepository(this._db);

  final Database _db;

  /// Inserts or updates [reminder] and its optional [ScheduleRule] in SQLite
  /// without triggering `ON DELETE CASCADE` on child `occurrences` rows.
  Future<void> save(Reminder reminder) async {
    await _db.transaction((txn) async {
      final map = reminder.toSqlMap();
      final updatedCount = await txn.update(
        'reminders',
        map,
        where: 'id = ?',
        whereArgs: [reminder.id],
      );
      if (updatedCount == 0) {
        await txn.insert('reminders', map);
      }
      if (reminder.scheduleRule != null) {
        await txn.insert(
          'schedule_rules',
          reminder.scheduleRule!.toSqlMap(reminder.id),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      } else {
        await txn.delete(
          'schedule_rules',
          where: 'reminder_id = ?',
          whereArgs: [reminder.id],
        );
      }
    });
  }

  /// Fetches a single [Reminder] (with [ScheduleRule] if recurring) by [id].
  Future<Reminder?> findById(String id) async {
    final rows = await _db.query(
      'reminders',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) {
      return null;
    }
    final rule = await _findRule(id);
    return Reminder.fromSqlMap(rows.first, scheduleRule: rule);
  }

  /// Returns reminders matching any of [states], ordered by next trigger time.
  Future<List<Reminder>> listByStates(List<ReminderState> states) async {
    if (states.isEmpty) {
      return const [];
    }
    final placeholders = List.filled(states.length, '?').join(', ');
    final rows = await _db.query(
      'reminders',
      where: 'state IN ($placeholders)',
      whereArgs: states.map((s) => s.storageKey).toList(),
      orderBy: 'COALESCE(snoozed_until, scheduled_at) ASC, created_at ASC',
    );
    if (rows.isEmpty) {
      return const [];
    }

    final ruleRows = await _db.query('schedule_rules');
    final rulesById = <String, ScheduleRule>{
      for (final row in ruleRows)
        row['reminder_id']! as String: ScheduleRule.fromSqlMap(row),
    };
    return rows
        .map(
          (row) => Reminder.fromSqlMap(
            row,
            scheduleRule: rulesById[row['id']! as String],
          ),
        )
        .toList();
  }

  /// Persists or updates an [Occurrence] record.
  Future<void> saveOccurrence(Occurrence occurrence) async {
    await _db.insert(
      'occurrences',
      occurrence.toSqlMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// Returns the currently unresolved [Occurrence] for [reminderId], if any.
  Future<Occurrence?> findOpenOccurrence(String reminderId) async {
    final rows = await _db.query(
      'occurrences',
      where: 'reminder_id = ? AND resolved_at IS NULL',
      whereArgs: [reminderId],
      orderBy: 'fired_at DESC',
      limit: 1,
    );
    if (rows.isEmpty) {
      return null;
    }
    return Occurrence.fromSqlMap(rows.first);
  }

  /// Lists all [Occurrence] records for [reminderId] ordered oldest-first.
  Future<List<Occurrence>> listOccurrences(String reminderId) async {
    final rows = await _db.query(
      'occurrences',
      where: 'reminder_id = ?',
      whereArgs: [reminderId],
      orderBy: 'fired_at ASC',
    );
    return rows.map(Occurrence.fromSqlMap).toList();
  }

  /// Lists resolved [Occurrence] records whose parent [Reminder] is not Deleted, newest first.
  Future<List<Occurrence>> listResolvedOccurrences() async {
    final rows = await _db.rawQuery(
      '''
      SELECT o.* FROM occurrences o
      INNER JOIN reminders r ON o.reminder_id = r.id
      WHERE o.resolved_at IS NOT NULL AND r.state != ?
      ORDER BY o.resolved_at DESC
      ''',
      [ReminderState.deleted.storageKey],
    );
    return rows.map(Occurrence.fromSqlMap).toList();
  }

  /// Fetches titles for all reminders matching [ids].
  Future<Map<String, String>> findTitlesByIds(Iterable<String> ids) async {
    final idList = ids.toSet().toList();
    if (idList.isEmpty) {
      return const {};
    }
    final placeholders = List.filled(idList.length, '?').join(', ');
    final rows = await _db.query(
      'reminders',
      columns: ['id', 'title'],
      where: 'id IN ($placeholders)',
      whereArgs: idList,
    );
    return {
      for (final row in rows) row['id']! as String: row['title']! as String,
    };
  }

  /// Permanently removes a [Reminder] and its related rows from SQLite.
  Future<void> deletePermanently(String id) async {
    await _db.transaction((txn) async {
      await txn.delete('occurrences', where: 'reminder_id = ?', whereArgs: [id]);
      await txn.delete('schedule_rules', where: 'reminder_id = ?', whereArgs: [id]);
      await txn.delete('reminders', where: 'id = ?', whereArgs: [id]);
    });
  }

  /// Permanently removes `Deleted` reminders whose `deleted_at` is at or before [cutoff].
  Future<int> deleteExpiredSince(DateTime cutoff) async {
    final rows = await _db.query(
      'reminders',
      columns: ['id'],
      where: 'state = ? AND deleted_at IS NOT NULL AND deleted_at <= ?',
      whereArgs: [ReminderState.deleted.storageKey, cutoff.millisecondsSinceEpoch],
    );
    for (final row in rows) {
      await deletePermanently(row['id']! as String);
    }
    return rows.length;
  }

  /// Loads global [QuietHoursConfig], falling back to defaults when unset.
  Future<QuietHoursConfig> loadQuietHours() async {
    final rows = await _db.query(
      'quiet_hours_config',
      where: 'id = 1',
      limit: 1,
    );
    if (rows.isEmpty) {
      return const QuietHoursConfig();
    }
    return QuietHoursConfig.fromSqlMap(rows.first);
  }

  /// Persists global [QuietHoursConfig].
  Future<void> saveQuietHours(QuietHoursConfig config) async {
    await _db.insert(
      'quiet_hours_config',
      config.toSqlMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<ScheduleRule?> _findRule(String reminderId) async {
    final ruleRows = await _db.query(
      'schedule_rules',
      where: 'reminder_id = ?',
      whereArgs: [reminderId],
      limit: 1,
    );
    if (ruleRows.isEmpty) {
      return null;
    }
    return ScheduleRule.fromSqlMap(ruleRows.first);
  }
}
