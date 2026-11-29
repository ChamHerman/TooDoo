import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

/// Opens and migrates the app-private TooDoo SQLite database.
class AppDatabase {
  static const int currentVersion = 6;
  static const String defaultFileName = 'toodoo.db';

  /// Opens the persistent on-device SQLite database.
  static Future<Database> openDefault() async {
    final dbDir = await getDatabasesPath();
    final dbPath = p.join(dbDir, defaultFileName);
    return openDatabase(
      dbPath,
      version: currentVersion,
      onConfigure: _onConfigure,
      onCreate: _onCreate,
      onUpgrade: _onUpgrade,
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
        singleInstance: false,
        onConfigure: _onConfigure,
        onCreate: _onCreate,
        onUpgrade: _onUpgrade,
      ),
    );
  }

  static Future<void> _onConfigure(Database db) async {
    await db.execute('PRAGMA foreign_keys = ON');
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
        next_occurrence_at INTEGER,
        snoozed_until INTEGER,
        timezone_anchor TEXT NOT NULL DEFAULT 'wall_clock',
        utc_offset_minutes INTEGER NOT NULL DEFAULT 0,
        missed_count INTEGER NOT NULL DEFAULT 0,
        follow_up_nag_minutes INTEGER,
        follow_up_nag_max_count INTEGER NOT NULL DEFAULT 10,
        nags_sent_count INTEGER NOT NULL DEFAULT 0,
        next_nag_at INTEGER,
        alarm_ringing INTEGER NOT NULL DEFAULT 0,
        deleted_at INTEGER,
        pre_delete_state TEXT,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX idx_reminders_state_scheduled ON reminders (state, scheduled_at)',
    );
    await _createV2Tables(db);
    await _createV3Tables(db);
    await _createV5Tables(db);
    await _createV6Tables(db);
  }

  static Future<void> _onUpgrade(
    Database db,
    int oldVersion,
    int newVersion,
  ) async {
    if (oldVersion < 2) {
      await db.execute(
        'ALTER TABLE reminders ADD COLUMN next_occurrence_at INTEGER',
      );
      await db.execute(
        "ALTER TABLE reminders ADD COLUMN timezone_anchor TEXT NOT NULL DEFAULT 'wall_clock'",
      );
      await db.execute(
        'ALTER TABLE reminders ADD COLUMN utc_offset_minutes INTEGER NOT NULL DEFAULT 0',
      );
      await db.execute(
        'ALTER TABLE reminders ADD COLUMN missed_count INTEGER NOT NULL DEFAULT 0',
      );
      await _createV2Tables(db);
    }
    if (oldVersion < 3) {
      await db.execute(
        'ALTER TABLE reminders ADD COLUMN follow_up_nag_minutes INTEGER',
      );
      await db.execute(
        'ALTER TABLE reminders ADD COLUMN follow_up_nag_max_count INTEGER NOT NULL DEFAULT 10',
      );
      await db.execute(
        'ALTER TABLE reminders ADD COLUMN nags_sent_count INTEGER NOT NULL DEFAULT 0',
      );
      await db.execute('ALTER TABLE reminders ADD COLUMN next_nag_at INTEGER');
      await db.execute(
        'ALTER TABLE reminders ADD COLUMN alarm_ringing INTEGER NOT NULL DEFAULT 0',
      );
      await _createV3Tables(db);
    }
    if (oldVersion < 4) {
      await db.execute('ALTER TABLE reminders ADD COLUMN deleted_at INTEGER');
      await db.execute(
        'ALTER TABLE reminders ADD COLUMN pre_delete_state TEXT',
      );
    }
    if (oldVersion < 5) {
      await _createV5Tables(db);
    }
    if (oldVersion < 6) {
      await _createV6Tables(db);
    }
  }

  static Future<void> _createV2Tables(Database db) async {
    await db.execute('''
      CREATE TABLE schedule_rules (
        reminder_id TEXT PRIMARY KEY,
        interval_value INTEGER NOT NULL,
        interval_unit TEXT NOT NULL,
        anchor_mode TEXT NOT NULL,
        active_hours_start INTEGER,
        active_hours_end INTEGER,
        weekdays_mask INTEGER,
        end_at INTEGER,
        max_occurrences INTEGER,
        issued_occurrences INTEGER NOT NULL DEFAULT 0,
        FOREIGN KEY (reminder_id) REFERENCES reminders(id) ON DELETE CASCADE
      )
    ''');
    await db.execute('''
      CREATE TABLE occurrences (
        id TEXT PRIMARY KEY,
        reminder_id TEXT NOT NULL,
        scheduled_for INTEGER NOT NULL,
        fired_at INTEGER NOT NULL,
        resolved_at INTEGER,
        resolution TEXT,
        missed_count INTEGER NOT NULL DEFAULT 1,
        FOREIGN KEY (reminder_id) REFERENCES reminders(id) ON DELETE CASCADE
      )
    ''');
    await db.execute(
      'CREATE INDEX idx_occurrences_reminder ON occurrences (reminder_id, fired_at)',
    );
  }

  static Future<void> _createV3Tables(Database db) async {
    await db.execute('''
      CREATE TABLE quiet_hours_config (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        enabled INTEGER NOT NULL,
        start_minutes INTEGER NOT NULL,
        end_minutes INTEGER NOT NULL,
        alarm_behavior TEXT NOT NULL,
        normal_and_nag_behavior TEXT NOT NULL
      )
    ''');
  }

  static Future<void> _createV5Tables(Database db) async {
    await db.execute('''
      CREATE TABLE app_preferences (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        palette TEXT NOT NULL,
        default_alert_mode TEXT NOT NULL,
        default_sticky_normal INTEGER NOT NULL,
        default_sticky_alarm INTEGER NOT NULL,
        default_follow_up_nag_max_count INTEGER NOT NULL,
        selected_chime TEXT NOT NULL,
        vibration_only INTEGER NOT NULL,
        mask_lock_screen INTEGER NOT NULL
      )
    ''');
  }

  static Future<void> _createV6Tables(Database db) async {
    await db.execute('''
      CREATE TABLE byok_config (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        preset TEXT NOT NULL,
        base_url TEXT NOT NULL,
        model TEXT NOT NULL
      )
    ''');
  }
}
