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
        const CountdownReminderInput(
          title: 'check laundry',
          offset: Duration(minutes: 45),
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

      final recurring = await coordinator.createRecurringSchedule(
        RecurringScheduleInput(
          title: 'hydrate',
          firstTriggerAt: DateTime(2026, 11, 27, 21, 30),
          rule: const ScheduleRule(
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

      expect(coordinator.recurringSchedules.single.id, recurring.id);

      // 21:30 fires Occurrence #1.
      clock.setNow(DateTime(2026, 11, 27, 21, 30));
      await coordinator.fireDueReminders();
      expect(coordinator.dueReminders.single.missedCount, 1);
      expect(coordinator.dueReminders.single.scheduledAt, DateTime(2026, 11, 27, 21, 30));
      expect(bridge.shownStickyNotifications.last.missedCount, 1);

      // User misses 21:30; at 22:00 Occurrence #2 coalesces into Missed x2.
      clock.setNow(DateTime(2026, 11, 27, 22, 0));
      await coordinator.fireDueReminders();
      expect(coordinator.dueReminders.length, 1);
      expect(coordinator.dueReminders.single.missedCount, 2);
      expect(bridge.shownStickyNotifications.last.missedCount, 2);

      // Next scheduled occurrence jumps over weekend (Sat/Sun) to Mon 2026-11-30 08:00.
      expect(
        coordinator.dueReminders.single.nextOccurrenceAt,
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
    'weekday skip without Active Hours preserves time of day and maxOccurrences counts coalesced occurrences accurately',
    () async {
      final db = await AppDatabase.openForTesting(databaseFactoryFfi);
      addTearDown(db.close);

      // Friday 2026-11-27 09:00
      final clock = FakeClock(DateTime(2026, 11, 27, 9, 0));
      final bridge = RecordingPlatformBridge();
      final coordinator = ReminderCoordinator(
        repository: SqliteReminderRepository(db),
        clock: clock,
        platformBridge: bridge,
      );
      await coordinator.initialize();

      // Daily Mon-Fri at 09:30 with no Active Hours and maxOccurrences = 2.
      final daily = await coordinator.createRecurringSchedule(
        RecurringScheduleInput(
          title: 'standup',
          firstTriggerAt: DateTime(2026, 11, 27, 9, 30),
          rule: const ScheduleRule(
            intervalValue: 1,
            intervalUnit: IntervalUnit.days,
            anchorMode: AnchorMode.fixedClock,
            weekdaysMask: WeekdayMask.weekdays,
            maxOccurrences: 2,
          ),
        ),
      );

      // Fri 09:30 fires (#1). Next occurrence skips Sat/Sun and preserves 09:30 on Mon.
      clock.setNow(DateTime(2026, 11, 27, 9, 30));
      await coordinator.fireDueReminders();
      expect(
        coordinator.dueReminders.single.nextOccurrenceAt,
        DateTime(2026, 11, 30, 9, 30),
      );

      // User misses Fri AND Mon (#2); Mon 09:30 coalesces -> maxOccurrences (2) reached!
      clock.setNow(DateTime(2026, 11, 30, 9, 30));
      await coordinator.fireDueReminders();
      expect(coordinator.dueReminders.single.missedCount, 2);
      expect(coordinator.dueReminders.single.nextOccurrenceAt, isNull);

      // Completing finishes the series instead of issuing a 3rd occurrence.
      final completed = await coordinator.completeReminder(daily.id);
      expect(completed.state, ReminderState.completed);
      expect(coordinator.recurringSchedules, isEmpty);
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

      final recurring = await coordinator.createRecurringSchedule(
        RecurringScheduleInput(
          title: 'take vitamin',
          firstTriggerAt: DateTime(2026, 11, 29, 10, 0),
          rule: const ScheduleRule(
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
      final completed = await coordinator.completeReminder(recurring.id);
      expect(completed.state, ReminderState.completed);
      expect(coordinator.recurringSchedules, isEmpty);
    },
  );

  test(
    'timezone and DST shifts preserve wall_clock schedule times + endAt while keeping utc_instant and relative snooze fixed',
    () async {
      final db = await AppDatabase.openForTesting(databaseFactoryFfi);
      addTearDown(db.close);

      // Start in EST (UTC-5) at 2026-03-07 10:00 local (15:00 UTC).
      final clock = FakeClock(
        DateTime.utc(2026, 3, 7, 15, 0),
        timeZoneId: 'America/New_York',
        utcOffset: const Duration(hours: -5),
      );
      final bridge = RecordingPlatformBridge();
      final coordinator = ReminderCoordinator(
        repository: SqliteReminderRepository(db),
        clock: clock,
        platformBridge: bridge,
      );
      await coordinator.initialize();

      // 2026-03-08 15:00 in EST (UTC-5) == 2026-03-08 20:00 UTC.
      final targetUtc = DateTime.utc(2026, 3, 8, 20, 0);
      final wallRecurring = await coordinator.createRecurringSchedule(
        RecurringScheduleInput(
          title: 'afternoon check',
          firstTriggerAt: targetUtc,
          rule: ScheduleRule(
            intervalValue: 1,
            intervalUnit: IntervalUnit.days,
            endAt: DateTime.utc(2026, 3, 10, 20, 0),
          ),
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
      final snoozedWall = await coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'snoozed item',
          triggerAt: DateTime.utc(2026, 3, 7, 15, 10),
          timezoneAnchor: TimezoneAnchor.wallClock,
        ),
      );
      clock.setNow(DateTime.utc(2026, 3, 7, 15, 10));
      await coordinator.fireDueReminders();
      await coordinator.snoozeReminder(
        snoozedWall.id,
        const Duration(minutes: 30),
      );
      final snoozeInstantBefore = coordinator.scheduledReminders
          .firstWhere((r) => r.id == snoozedWall.id)
          .snoozedUntil!;

      // DST spring forward (UTC-5 -> UTC-4): wall_clock shifts -1h (19:00 UTC == 15:00 EDT),
      // while utc_instant & active relative snooze stay at their exact UTC instants.
      clock.setTimeZone('America/New_York', const Duration(hours: -4));
      await coordinator.handleTimezoneChanged();

      final updatedWall = coordinator.recurringSchedules
          .firstWhere((r) => r.id == wallRecurring.id);
      final updatedUtc = coordinator.scheduledReminders
          .firstWhere((r) => r.id == utcAnchored.id);
      final updatedSnooze = coordinator.scheduledReminders
          .firstWhere((r) => r.id == snoozedWall.id);

      expect(updatedWall.scheduledAt.toUtc(), DateTime.utc(2026, 3, 8, 19, 0));
      expect(
        clock.toWallClock(updatedWall.scheduledAt),
        DateTime.utc(2026, 3, 8, 15, 0),
      );
      expect(
        updatedWall.scheduleRule!.endAt!.toUtc(),
        DateTime.utc(2026, 3, 10, 19, 0),
      );
      expect(updatedUtc.scheduledAt.toUtc(), DateTime.utc(2026, 3, 8, 20, 0));
      expect(
        clock.toWallClock(updatedUtc.scheduledAt),
        DateTime.utc(2026, 3, 8, 16, 0),
      );
      expect(
        updatedSnooze.snoozedUntil!.toUtc(),
        snoozeInstantBefore.toUtc(),
      );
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

      final monthly = await coordinator.createRecurringSchedule(
        RecurringScheduleInput(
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

      // Mar 28 exceeds endAt (Mar 15), so completing Feb completes the series.
      clock.setNow(DateTime(2026, 2, 28, 10, 0));
      await coordinator.fireDueReminders();
      final completed = await coordinator.completeReminder(monthly.id);
      expect(completed.state, ReminderState.completed);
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
