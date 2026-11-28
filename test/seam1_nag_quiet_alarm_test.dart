import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:toodoo/src/app.dart';
import 'package:toodoo/src/application/reminder_coordinator.dart';
import 'package:toodoo/src/data/app_database.dart';
import 'package:toodoo/src/data/reminder_repository.dart';
import 'package:toodoo/src/domain/quiet_hours.dart';
import 'package:toodoo/src/domain/reminder.dart';
import 'package:toodoo/src/domain/schedule_rule.dart';

import 'seam1_one_shot_reminder_test.dart'
    show FakeClock, RecordingPlatformBridge;

void main() {
  sqfliteFfiInit();

  test(
    'Follow-Up Nag fires brief Normal nags up to followUpNagMaxCount, stops on Snooze or Complete mid-sequence, and honors Recurring + Nag trigger priority',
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

      final alarmNag = await coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'pay tarumt fees',
          triggerAt: DateTime(2026, 11, 29, 10, 0),
          alertMode: AlertMode.alarm,
          sticky: true,
          followUpNag: const FollowUpNagConfig(intervalMinutes: 10, maxCount: 3),
        ),
      );

      // 10:00 -> fires Alarm once + registers Sticky notification once.
      clock.setNow(DateTime(2026, 11, 29, 10, 0));
      await coordinator.fireDueReminders();
      expect(bridge.startedAlarmIds, [alarmNag.id]);
      expect(bridge.shownStickyNotifications.length, 1);
      expect(bridge.sentFollowUpNags, isEmpty);

      // 10:10, 10:20, 10:30 -> 3 brief Normal nags, never re-starting Alarm.
      for (var i = 1; i <= 3; i++) {
        clock.advance(const Duration(minutes: 10));
        await coordinator.fireDueReminders();
        expect(bridge.sentFollowUpNags.length, i);
        expect(bridge.startedAlarmIds.length, 1);
      }

      // 10:40 -> safety cap of 3 reached, no 4th nag sent.
      clock.advance(const Duration(minutes: 10));
      await coordinator.fireDueReminders();
      expect(bridge.sentFollowUpNags.length, 3);
      expect(coordinator.dueReminders.single.sticky, isTrue);

      await coordinator.completeReminder(alarmNag.id);
      expect(coordinator.dueReminders, isEmpty);

      // Mid-sequence cancellation: snoozing after 1st nag halts remaining 4 nags.
      final midNag = await coordinator.createRecurringSchedule(
        RecurringScheduleInput(
          title: 'hourly posture',
          firstTriggerAt: DateTime(2026, 11, 29, 12, 0),
          rule: const ScheduleRule(
            intervalValue: 1,
            intervalUnit: IntervalUnit.hours,
          ),
          followUpNag: const FollowUpNagConfig(intervalMinutes: 10, maxCount: 5),
        ),
      );
      clock.setNow(DateTime(2026, 11, 29, 12, 0));
      await coordinator.fireDueReminders();
      expect(bridge.scheduledTriggers.last.triggerAt, DateTime(2026, 11, 29, 12, 10));

      clock.setNow(DateTime(2026, 11, 29, 12, 10));
      await coordinator.fireDueReminders();
      expect(bridge.sentFollowUpNags.length, 4);

      await coordinator.snoozeReminder(midNag.id, const Duration(minutes: 25));
      clock.setNow(DateTime(2026, 11, 29, 12, 20));
      await coordinator.fireDueReminders();
      expect(bridge.sentFollowUpNags.length, 4);
    },
  );

  test(
    'Quiet Hours persists across SQLite reload and enforces Alarm downgrade vs ringNormally and Normal/Nag postSilently, deferToEnd, and skip',
    () async {
      final db = await AppDatabase.openForTesting(databaseFactoryFfi);
      addTearDown(db.close);

      final clock = FakeClock(DateTime(2026, 11, 29, 22, 30));
      final bridge = RecordingPlatformBridge();
      final repo = SqliteReminderRepository(db);
      final coordinator = ReminderCoordinator(
        repository: repo,
        clock: clock,
        platformBridge: bridge,
      );
      await coordinator.initialize();

      await coordinator.updateQuietHours(
        const QuietHoursConfig(
          enabled: true,
          startMinutes: 23 * 60, // 23:00
          endMinutes: 7 * 60 + 30, // 07:30
          alarmBehavior: QuietAlarmBehavior.downgradeToSilent,
          normalAndNagBehavior:
              QuietNormalAndNagBehavior.postSilentlyAndPauseNags,
        ),
      );

      // Verify QuietHoursConfig persistence across coordinator reload.
      final reloaded = ReminderCoordinator(
        repository: repo,
        clock: clock,
        platformBridge: bridge,
      );
      await reloaded.initialize();
      expect(reloaded.quietHours.enabled, isTrue);
      expect(reloaded.quietHours.endMinutes, 7 * 60 + 30);

      final nightAlarm = await reloaded.createOneShotReminder(
        OneShotReminderInput(
          title: 'late server check',
          triggerAt: DateTime(2026, 11, 30, 1, 0),
          alertMode: AlertMode.alarm,
          sticky: true,
        ),
      );
      final nightNormal = await reloaded.createOneShotReminder(
        OneShotReminderInput(
          title: 'morning prep',
          triggerAt: DateTime(2026, 11, 30, 1, 0),
          alertMode: AlertMode.normal,
          sticky: false,
          followUpNag: const FollowUpNagConfig(intervalMinutes: 15),
        ),
      );

      // 01:00 inside 23:00-07:30 -> Alarm downgraded to silent Sticky, Normal silent, nag paused to 07:30.
      clock.setNow(DateTime(2026, 11, 30, 1, 0));
      await reloaded.fireDueReminders();

      expect(bridge.startedAlarmIds, isEmpty);
      expect(bridge.shownStickyNotifications.single.reminderId, nightAlarm.id);
      expect(bridge.shownStickyNotifications.single.silent, isTrue);
      expect(bridge.shownNormalNotifications.single.reminderId, nightNormal.id);
      expect(bridge.shownNormalNotifications.single.silent, isTrue);
      expect(bridge.sentFollowUpNags, isEmpty);

      // At 02:00 still inside Quiet Hours -> nag remains paused.
      clock.setNow(DateTime(2026, 11, 30, 2, 0));
      await reloaded.fireDueReminders();
      expect(bridge.sentFollowUpNags, isEmpty);

      // At 07:30 Quiet Hours end -> paused Follow-Up Nag resumes.
      clock.setNow(DateTime(2026, 11, 30, 7, 30));
      await reloaded.fireDueReminders();
      expect(bridge.sentFollowUpNags.single.reminderId, nightNormal.id);

      // Snoozing an Alarm into Quiet Hours under downgradeToSilent stays silent.
      await reloaded.snoozeReminder(nightAlarm.id, const Duration(hours: 16)); // 23:30
      clock.setNow(DateTime(2026, 11, 30, 23, 30));
      await reloaded.fireDueReminders();
      expect(bridge.startedAlarmIds, isEmpty);
      expect(bridge.shownStickyNotifications.last.silent, isTrue);

      // Verify ringNormally + deferToEnd (preserving Fixed Clock cadence).
      await reloaded.updateQuietHours(
        const QuietHoursConfig(
          enabled: true,
          startMinutes: 23 * 60,
          endMinutes: 7 * 60 + 30,
          alarmBehavior: QuietAlarmBehavior.ringNormally,
          normalAndNagBehavior: QuietNormalAndNagBehavior.deferToEnd,
        ),
      );

      final deferredFixed = await reloaded.createRecurringSchedule(
        RecurringScheduleInput(
          title: 'fixed 2h hydration',
          firstTriggerAt: DateTime(2026, 12, 1, 1, 0),
          rule: const ScheduleRule(
            intervalValue: 2,
            intervalUnit: IntervalUnit.hours,
            anchorMode: AnchorMode.fixedClock,
          ),
          alertMode: AlertMode.normal,
        ),
      );
      final loudAlarm = await reloaded.createOneShotReminder(
        OneShotReminderInput(
          title: 'urgent page',
          triggerAt: DateTime(2026, 12, 1, 2, 0),
          alertMode: AlertMode.alarm,
        ),
      );

      clock.setNow(DateTime(2026, 12, 1, 2, 0));
      await reloaded.fireDueReminders();

      expect(bridge.startedAlarmIds, [loudAlarm.id]);
      expect(
        reloaded.recurringSchedules
            .firstWhere((r) => r.id == deferredFixed.id)
            .scheduledAt,
        DateTime(2026, 12, 1, 7, 30),
      );

      // At 07:30 deferred Normal fires loudly, and completing preserves Fixed Clock (09:00, not 09:30).
      clock.setNow(DateTime(2026, 12, 1, 7, 30));
      await reloaded.fireDueReminders();
      expect(
        bridge.shownNormalNotifications
            .where((n) => n.reminderId == deferredFixed.id)
            .single
            .silent,
        isFalse,
      );
      final nextAligned = await reloaded.completeReminder(deferredFixed.id);
      expect(nextAligned.scheduledAt, DateTime(2026, 12, 1, 9, 0));

      // Verify skip on recurring, snoozed recurring, one-shot, and due nags.
      await reloaded.updateQuietHours(
        const QuietHoursConfig(
          enabled: true,
          startMinutes: 23 * 60,
          endMinutes: 7 * 60 + 30,
          alarmBehavior: QuietAlarmBehavior.downgradeToSilent,
          normalAndNagBehavior: QuietNormalAndNagBehavior.skip,
        ),
      );
      final skippedOneShot = await reloaded.createOneShotReminder(
        OneShotReminderInput(
          title: 'skip me',
          triggerAt: DateTime(2026, 12, 2, 1, 0),
        ),
      );
      final skippedRec = await reloaded.createRecurringSchedule(
        RecurringScheduleInput(
          title: 'hourly check',
          firstTriggerAt: DateTime(2026, 12, 2, 1, 0),
          rule: const ScheduleRule(
            intervalValue: 1,
            intervalUnit: IntervalUnit.hours,
          ),
          alertMode: AlertMode.normal,
        ),
      );

      clock.setNow(DateTime(2026, 12, 2, 1, 0));
      await reloaded.fireDueReminders();
      expect(
        reloaded.dueReminders.where((r) => r.id == skippedOneShot.id),
        isEmpty,
      );
      expect(
        reloaded.scheduledReminders.where((r) => r.id == skippedOneShot.id),
        isEmpty,
      );
      expect(
        reloaded.recurringSchedules
            .firstWhere((r) => r.id == skippedRec.id)
            .scheduledAt,
        DateTime(2026, 12, 2, 8, 0),
      );

      // Snoozed recurring waking inside Quiet Hours skips wakeup without killing recurring series.
      clock.setNow(DateTime(2026, 12, 2, 8, 0));
      await reloaded.fireDueReminders();
      await reloaded.snoozeReminder(skippedRec.id, const Duration(hours: 16)); // 00:00 next day
      clock.setNow(DateTime(2026, 12, 3, 0, 0));
      await reloaded.fireDueReminders();
      final afterSnoozeSkip = reloaded.recurringSchedules
          .firstWhere((r) => r.id == skippedRec.id);
      expect(afterSnoozeSkip.state, ReminderState.scheduled);
      expect(afterSnoozeSkip.scheduledAt, DateTime(2026, 12, 3, 8, 0));
    },
  );

  testWidgets(
    'same-minute overlapping Alarms render one unified Alarm Queue Card with per-item and bulk actions, and Follow-Up Nag edits on Due schedule nags',
    (tester) async {
      final db = await AppDatabase.openForTesting(databaseFactoryFfiNoIsolate);
      addTearDown(db.close);

      final clock = FakeClock(DateTime(2026, 11, 29, 7, 50));
      final bridge = RecordingPlatformBridge();
      final coordinator = ReminderCoordinator(
        repository: SqliteReminderRepository(db),
        clock: clock,
        platformBridge: bridge,
      );
      await coordinator.initialize();

      final reminderA = await coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'take medicine',
          triggerAt: DateTime(2026, 11, 29, 8, 0),
          alertMode: AlertMode.alarm,
          sticky: true,
        ),
      );
      final reminderB = await coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'feed cat',
          triggerAt: DateTime(2026, 11, 29, 8, 0),
          alertMode: AlertMode.alarm,
          sticky: true,
        ),
      );

      await tester.pumpWidget(TooDooApp(coordinator: coordinator));
      await tester.pumpAndSettle();

      // Open Quiet Hours sheet and enable Quiet Hours (start 23:00..07:30 won't block 08:00).
      await tester.tap(find.byKey(const Key('quiet_hours_button')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('quiet_hours_enabled_switch')));
      await tester.tap(find.byKey(const Key('quiet_hours_save_button')));
      await tester.pumpAndSettle();
      expect(coordinator.quietHours.enabled, isTrue);

      // Fire both 08:00 Alarms -> unified combined Alarm Queue Card appears.
      clock.setNow(DateTime(2026, 11, 29, 8, 0));
      await coordinator.fireDueReminders();
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('unified_alarm_queue_card')),
        findsOneWidget,
      );
      expect(find.text('take medicine'), findsOneWidget);
      expect(find.text('feed cat'), findsOneWidget);

      // Bulk Snooze All +15m clears unified card.
      await tester.tap(find.byKey(const Key('alarm_queue_snooze_all_15m')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('unified_alarm_queue_card')), findsNothing);
      expect(coordinator.scheduledReminders.length, 2);

      // Advance 15m -> both re-fire; resolve B per-item Done, leaving A in regular Due.
      clock.advance(const Duration(minutes: 15));
      await coordinator.fireDueReminders();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('unified_alarm_queue_card')), findsOneWidget);

      await tester.tap(find.byKey(Key('queue_done_${reminderB.id}')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('unified_alarm_queue_card')), findsNothing);
      expect(coordinator.dueReminders.single.id, reminderA.id);

      // Edit Due reminderA in UI to enable Follow-Up Nag -> first nag fires 5m later.
      await tester.tap(find.byKey(Key('reminder_card_${reminderA.id}')));
      await tester.pumpAndSettle();
      final nagToggle = find.byKey(const Key('follow_up_nag_toggle'));
      await tester.ensureVisible(nagToggle);
      await tester.tap(nagToggle);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('follow_up_nag_minutes_field')),
        '5',
      );
      await tester.tap(find.byKey(const Key('quick_create_save_button')));
      await tester.pumpAndSettle();

      clock.advance(const Duration(minutes: 5));
      await coordinator.fireDueReminders();
      expect(bridge.sentFollowUpNags.single.reminderId, reminderA.id);
    },
  );
}
