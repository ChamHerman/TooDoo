import 'package:sqflite/sqflite.dart';

import '../domain/reminder.dart';

/// Local SQLite repository for persisting and querying [Reminder] records.
class SqliteReminderRepository {
  const SqliteReminderRepository(this._db);

  final Database _db;

  /// Inserts or replaces [reminder] in SQLite.
  Future<void> save(Reminder reminder) async {
    await _db.insert(
      'reminders',
      reminder.toSqlMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// Fetches a single [Reminder] by [id], or null if not found.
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
    return Reminder.fromSqlMap(rows.first);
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
    return rows.map(Reminder.fromSqlMap).toList();
  }
}
