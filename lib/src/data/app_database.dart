import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

/// Opens and migrates the app-private TooDoo SQLite database.
class AppDatabase {
  static const int currentVersion = 1;
  static const String defaultFileName = 'toodoo.db';

  /// Opens the persistent on-device SQLite database.
  static Future<Database> openDefault() async {
    final dbDir = await getDatabasesPath();
    final dbPath = p.join(dbDir, defaultFileName);
    return openDatabase(
      dbPath,
      version: currentVersion,
      onCreate: _onCreate,
    );
  }

  /// Opens an isolated SQLite database (in-memory by default) for Seam 1 tests.
  static Future<Database> openForTesting(
    DatabaseFactory factory, {
    String path = inMemoryDatabasePath,
  }) {
    return factory.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: currentVersion,
        onCreate: _onCreate,
      ),
    );
  }

  static Future<void> _onCreate(Database db, int version) async {
    await db.execute('''
      CREATE TABLE reminders (
        id TEXT PRIMARY KEY,
        title TEXT NOT NULL,
        notes TEXT,
        kind TEXT NOT NULL,
        state TEXT NOT NULL,
        alert_mode TEXT NOT NULL,
        sticky INTEGER NOT NULL,
        scheduled_at INTEGER NOT NULL,
        snoozed_until INTEGER,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX idx_reminders_state_scheduled ON reminders (state, scheduled_at)',
    );
  }
}
