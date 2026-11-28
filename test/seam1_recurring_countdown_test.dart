import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:toodoo/src/application/reminder_coordinator.dart';
import 'package:toodoo/src/data/app_database.dart';
import 'package:toodoo/src/data/reminder_repository.dart';
import 'package:toodoo/src/domain/reminder.dart';
import 'package:toodoo/src/domain/schedule_rule.dart';

import 'seam1_one_shot_reminder_test.dart'
    show FakeClock, RecordingPlatformBridge;

void main() {
  sqfliteFfiInit();

  test(
    'countdown reminder schedules relative offset and fires Due on expiration',
    () async {
      final db = await AppDatabase.openForTesting(databaseFactoryFfi);
      addTearDown(db.close);

      final clock = FakeClock(DateTime(2026, 11, 29, 10, 0));
      final bridge = RecordingPlatformBridge();
      final coordinator = ReminderCoordinator(
        repository: SqliteReminderRepository(db),
        clock: clock,
        platformBridge: bridge,
      );
      await coordinator.initialize();

      final countdown = await coordinator.createCountdownReminder(
        CountdownReminderInput(
          title: 'check laundry',
          offset: const Duration(minutes: 45),
          alertMode: AlertMode.normal,
          sticky: true,
        ),
      );

      expect(countdown.kind, ReminderKind.countdown);
      expect(countdown.scheduledAt, DateTime(2026, 11, 29, 10, 45));
      expect(coordinator.scheduledReminders.single.id, countdown.id);

      clock.advance(const Duration(minutes: 45));
      await coordinator.fireDueReminders();

      expect(coordinator.dueReminders.single.id, countdown.id);
      expect(bridge.shownStickyNotifications.single.reminderId, countdown.id);
    },
  );

  test(
    'recurring Fixed Clock schedule coalesces missed occurrences into Missed xN, logs Occurrence on completion, and skips Active Hours + weekends',
    () async {
      final db = await AppDatabase.openForTesting(databaseFactoryFfi);
      addTearDown(db.close);

      // Friday 2026-11-27 21:00
      final clock = FakeClock(DateTime(2026, 11, 27, 21, 0));
      final bridge = RecordingPlatformBridge();
      final repo = SqliteReminderRepository(db);
      final coordinator = ReminderCoordinator(
        repository: repo,
        clock: clock,
        platformBridge: bridge,
      );
      await coordinator.initialize();

      // Every 30 minutes, Mon-Fri, Active Hours 08:00-22:00, starting Fri 21:30.
      final recurring = await coordinator.createRecurringReminder(
        RecurringReminderInput(
          title: 'hydrate',
          firstTriggerAt: DateTime(2026, 11, 27, 21, 30),
          rule: ScheduleRule(
            intervalValue: 30,
            intervalUnit: IntervalUnit.minutes,
            anchorMode: AnchorMode.fixedClock,
            activeHoursStartMinutes: 8 * 60,
            activeHoursEndMinutes: 22 * 60,
            weekdaysMask: WeekdayMask.weekdays,
          ),
          alertMode: AlertMode.normal,
          sticky: true,
        ),
      );

      expect(coordinator.recurringReminders.single.id, recurring.id);

      // 21:30 fires Occurrence #1.
      clock.setNow(DateTime(2026, 11, 27, 21, 30));
      await coordinator.fireDueReminders();
      expect(coordinator.dueReminders.single.missedCount, 1);
      expect(bridge.shownStickyNotifications.last.missedCount, 1);

      // User misses 21:30; at 22:00 Occurrence #2 coalesces into Missed x2.
      clock.setNow(DateTime(2026, 11, 27, 22, 0));
      await coordinator.fireDueReminders();
      expect(coordinator.dueReminders.length, 1);
      expect(coordinator.dueReminders.single.missedCount, 2);
      expect(bridge.shownStickyNotifications.last.missedCount, 2);

      // Next scheduled trigger jumps over weekend (Sat/Sun) to Mon 2026-11-30 08:00.
      expect(
        coordinator.dueReminders.single.scheduledAt,
        DateTime(2026, 11, 30, 8, 0),
      );

      // Complete at 22:10 -> logs resolved Occurrence with missedCount=2 and schedules Mon 08:00.
      clock.setNow(DateTime(2026, 11, 27, 22, 10));
      final afterComplete = await coordinator.completeReminder(recurring.id);
      expect(afterComplete.state, ReminderState.scheduled);
      expect(afterComplete.missedCount, 0);
      expect(afterComplete.scheduledAt, DateTime(2026, 11, 30, 8, 0));

      final occurrences = await repo.listOccurrences(recurring.id);
      expect(occurrences.length, 1);
      expect(occurrences.single.missedCount, 2);
      expect(occurrences.single.resolution, OccurrenceResolution.completed);
    },
  );

  test(
    'After Completion anchor computes next trigger from completion time and respects maxOccurrences',
    () async {
      final db = await AppDatabase.openForTesting(databaseFactoryFfi);
      addTearDown(db.close);

      final clock = FakeClock(DateTime(2026, 11, 29, 9, 0));
      final bridge = RecordingPlatformBridge();
      final coordinator = ReminderCoordinator(
        repository: SqliteReminderRepository(db),
        clock: clock,
        platformBridge: bridge,
      );
      await coordinator.initialize();

      final recurring = await coordinator.createRecurringReminder(
        RecurringReminderInput(
          title: 'take vitamin',
          firstTriggerAt: DateTime(2026, 11, 29, 10, 0),
          rule: ScheduleRule(
            intervalValue: 2,
            intervalUnit: IntervalUnit.hours,
            anchorMode: AnchorMode.afterCompletion,
            maxOccurrences: 2,
          ),
        ),
      );

      // Fires at 10:00; user delays completing until 10:45.
      clock.setNow(DateTime(2026, 11, 29, 10, 0));
      await coordinator.fireDueReminders();
      clock.setNow(DateTime(2026, 11, 29, 10, 45));
      final second = await coordinator.completeReminder(recurring.id);

      expect(second.state, ReminderState.scheduled);
      expect(second.scheduledAt, DateTime(2026, 11, 29, 12, 45));

      // Second occurrence fires at 12:45 and completing hits maxOccurrences=2.
      clock.setNow(DateTime(2026, 11, 29, 12, 45));
      await coordinator.fireDueReminders();
      final finished = await coordinator.completeReminder(recurring.id);
      expect(finished.state, ReminderState.completed);
      expect(coordinator.recurringReminders, isEmpty);
    },
  );

  test(
    'timezone change shifts wall_clock reminders to keep local hour while keeping utc_instant fixed',
    () async {
      final db = await AppDatabase.openForTesting(databaseFactoryFfi);
      addTearDown(db.close);

      // Start in UTC+8 at 2026-11-29 10:00 local (02:00 UTC).
      final clock = FakeClock(
        DateTime.utc(2026, 11, 29, 2, 0),
        utcOffset: const Duration(hours: 8),
      );
      final bridge = RecordingPlatformBridge();
      final coordinator = ReminderCoordinator(
        repository: SqliteReminderRepository(db),
        clock: clock,
        platformBridge: bridge,
      );
      await coordinator.initialize();

      // 2026-11-30 15:00 in UTC+8 == 2026-11-30 07:00 UTC.
      final targetUtc = DateTime.utc(2026, 11, 30, 7, 0);
      final wallClock = await coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'local 3pm',
          triggerAt: targetUtc,
          timezoneAnchor: TimezoneAnchor.wallClock,
        ),
      );
      final utcAnchored = await coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'sync call',
          triggerAt: targetUtc,
          timezoneAnchor: TimezoneAnchor.utcInstant,
        ),
      );

      // Travel to UTC+9: wall_clock adjusts instant by -1h so local wall clock stays 15:00;
      // utc_instant stays at 07:00 UTC (16:00 local in UTC+9).
      clock.setTimeZone('Asia/Tokyo', const Duration(hours: 9));
      await coordinator.handleTimezoneChanged();

      final updatedWall = coordinator.scheduledReminders
          .firstWhere((r) => r.id == wallClock.id);
      final updatedUtc = coordinator.scheduledReminders
          .firstWhere((r) => r.id == utcAnchored.id);

      expect(updatedWall.scheduledAt.toUtc(), DateTime.utc(2026, 11, 30, 6, 0));
      expect(clock.toWallClock(updatedWall.scheduledAt), DateTime.utc(2026, 11, 30, 15, 0));
      expect(updatedUtc.scheduledAt.toUtc(), DateTime.utc(2026, 11, 30, 7, 0));
      expect(clock.toWallClock(updatedUtc.scheduledAt), DateTime.utc(2026, 11, 30, 16, 0));
      expect(bridge.scheduledTriggers.last.reminderId, wallClock.id);
    },
  );

  test(
    'monthly recurring clamps Jan 31 to Feb 28 and stops cleanly at endAt boundary',
    () async {
      final db = await AppDatabase.openForTesting(databaseFactoryFfi);
      addTearDown(db.close);

      final clock = FakeClock(DateTime(2026, 1, 31, 9, 0));
      final bridge = RecordingPlatformBridge();
      final coordinator = ReminderCoordinator(
        repository: SqliteReminderRepository(db),
        clock: clock,
        platformBridge: bridge,
      );
      await coordinator.initialize();

      final monthly = await coordinator.createRecurringReminder(
        RecurringReminderInput(
          title: 'rent payment',
          firstTriggerAt: DateTime(2026, 1, 31, 10, 0),
          rule: ScheduleRule(
            intervalValue: 1,
            intervalUnit: IntervalUnit.months,
            anchorMode: AnchorMode.fixedClock,
            endAt: DateTime(2026, 3, 15, 0, 0),
          ),
        ),
      );

      clock.setNow(DateTime(2026, 1, 31, 10, 0));
      await coordinator.fireDueReminders();
      final feb = await coordinator.completeReminder(monthly.id);
      expect(feb.state, ReminderState.scheduled);
      expect(feb.scheduledAt, DateTime(2026, 2, 28, 10, 0));

      // Mar 28 exceeds endAt (Mar 15), so completing Feb finishes the series.
      clock.setNow(DateTime(2026, 2, 28, 10, 0));
      await coordinator.fireDueReminders();
      final ended = await coordinator.completeReminder(monthly.id);
      expect(ended.state, ReminderState.completed);
    },
  );

  test(
    'SQLite v1 database migrates cleanly to v2 preserving existing reminders',
    () async {
      final tempDir = Directory.systemTemp.createTempSync('toodoo_v1_mig_');
      addTearDown(() => tempDir.deleteSync(recursive: true));
      final dbPath = p.join(tempDir.path, 'legacy.db');

      final v1Db = await databaseFactoryFfi.openDatabase(
        dbPath,
        options: OpenDatabaseOptions(
          version: 1,
          onCreate: (db, _) async {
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
            await db.insert('reminders', {
              'id': 'legacy-1',
              'title': 'legacy fee',
              'notes': null,
              'kind': 'one_shot_datetime',
              'state': 'scheduled',
              'alert_mode': 'normal',
              'sticky': 0,
              'scheduled_at': DateTime(2026, 12, 1, 9, 0).millisecondsSinceEpoch,
              'snoozed_until': null,
              'created_at': DateTime(2026, 11, 29, 9, 0).millisecondsSinceEpoch,
              'updated_at': DateTime(2026, 11, 29, 9, 0).millisecondsSinceEpoch,
            });
          },
        ),
      );
      await v1Db.close();

      final migratedDb = await AppDatabase.openForTesting(
        databaseFactoryFfi,
        path: dbPath,
      );
      addTearDown(migratedDb.close);

      final coordinator = ReminderCoordinator(
        repository: SqliteReminderRepository(migratedDb),
        clock: FakeClock(DateTime(2026, 11, 29, 10, 0)),
        platformBridge: RecordingPlatformBridge(),
      );
      await coordinator.initialize();

      expect(coordinator.scheduledReminders.single.id, 'legacy-1');
      expect(coordinator.scheduledReminders.single.title, 'legacy fee');
    },
  );
}
