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
    'Follow-Up Nag fires brief Normal nags up to followUpNagMaxCount without altering Sticky or re-triggering Alarm',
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
          followUpNagMinutes: 10,
          followUpNagMaxCount: 3,
        ),
      );

      // 10:00 -> fires Alarm once + pins Sticky notification once.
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
    },
  );

  test(
    'Quiet Hours midnight window enforces Alarm downgrade vs ringNormally and Normal/Nag postSilently, deferToEnd, and skip',
    () async {
      final db = await AppDatabase.openForTesting(databaseFactoryFfi);
      addTearDown(db.close);

      final clock = FakeClock(DateTime(2026, 11, 29, 22, 30));
      final bridge = RecordingPlatformBridge();
      final coordinator = ReminderCoordinator(
        repository: SqliteReminderRepository(db),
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

      final nightAlarm = await coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'late server check',
          triggerAt: DateTime(2026, 11, 30, 1, 0),
          alertMode: AlertMode.alarm,
          sticky: true,
        ),
      );
      final nightNormal = await coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'morning prep',
          triggerAt: DateTime(2026, 11, 30, 1, 0),
          alertMode: AlertMode.normal,
          sticky: false,
          followUpNagMinutes: 15,
        ),
      );

      // 01:00 inside 23:00-07:30 -> Alarm downgraded to silent Sticky, Normal posted silently, nag paused until 07:30.
      clock.setNow(DateTime(2026, 11, 30, 1, 0));
      await coordinator.fireDueReminders();

      expect(bridge.startedAlarmIds, isEmpty);
      expect(bridge.shownStickyNotifications.single.reminderId, nightAlarm.id);
      expect(bridge.shownStickyNotifications.single.silent, isTrue);
      expect(bridge.shownNormalNotifications.single.reminderId, nightNormal.id);
      expect(bridge.shownNormalNotifications.single.silent, isTrue);
      expect(bridge.sentFollowUpNags, isEmpty);

      // At 02:00 still inside Quiet Hours -> nag remains paused.
      clock.setNow(DateTime(2026, 11, 30, 2, 0));
      await coordinator.fireDueReminders();
      expect(bridge.sentFollowUpNags, isEmpty);

      // At 07:30 Quiet Hours end -> paused Follow-Up Nag resumes.
      clock.setNow(DateTime(2026, 11, 30, 7, 30));
      await coordinator.fireDueReminders();
      expect(bridge.sentFollowUpNags.single.reminderId, nightNormal.id);

      // Verify ringNormally + deferToEnd on next night.
      await coordinator.updateQuietHours(
        const QuietHoursConfig(
          enabled: true,
          startMinutes: 23 * 60,
          endMinutes: 7 * 60 + 30,
          alarmBehavior: QuietAlarmBehavior.ringNormally,
          normalAndNagBehavior: QuietNormalAndNagBehavior.deferToEnd,
        ),
      );

      final deferredNormal = await coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'deferred note',
          triggerAt: DateTime(2026, 12, 1, 2, 0),
          alertMode: AlertMode.normal,
        ),
      );
      final loudAlarm = await coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'urgent page',
          triggerAt: DateTime(2026, 12, 1, 2, 0),
          alertMode: AlertMode.alarm,
        ),
      );

      clock.setNow(DateTime(2026, 12, 1, 2, 0));
      await coordinator.fireDueReminders();

      expect(bridge.startedAlarmIds, [loudAlarm.id]);
      expect(
        coordinator.scheduledReminders
            .firstWhere((r) => r.id == deferredNormal.id)
            .scheduledAt,
        DateTime(2026, 12, 1, 7, 30),
      );

      // At 07:30 deferred Normal fires loudly (silent: false).
      clock.setNow(DateTime(2026, 12, 1, 7, 30));
      await coordinator.fireDueReminders();
      expect(
        bridge.shownNormalNotifications
            .where((n) => n.reminderId == deferredNormal.id)
            .single
            .silent,
        isFalse,
      );

      // Verify skip behavior on Normal recurring occurrence inside Quiet Hours.
      await coordinator.updateQuietHours(
        const QuietHoursConfig(
          enabled: true,
          startMinutes: 23 * 60,
          endMinutes: 7 * 60 + 30,
          alarmBehavior: QuietAlarmBehavior.downgradeToSilent,
          normalAndNagBehavior: QuietNormalAndNagBehavior.skip,
        ),
      );
      final skippedRec = await coordinator.createRecurringSchedule(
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
      await coordinator.fireDueReminders();
      expect(
        coordinator.dueReminders.where((r) => r.id == skippedRec.id),
        isEmpty,
      );
      expect(
        coordinator.recurringSchedules
            .firstWhere((r) => r.id == skippedRec.id)
            .scheduledAt,
        DateTime(2026, 12, 2, 8, 0),
      );
    },
  );

  testWidgets(
    'same-minute overlapping Alarms render one unified Alarm Queue Card with per-item and bulk actions, and Quiet Hours editor saves config',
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

      final alarmA = await coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'take medicine',
          triggerAt: DateTime(2026, 11, 29, 8, 0),
          alertMode: AlertMode.alarm,
          sticky: true,
        ),
      );
      final alarmB = await coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'feed cat',
          triggerAt: DateTime(2026, 11, 29, 8, 0),
          alertMode: AlertMode.alarm,
          sticky: true,
        ),
      );

      await tester.pumpWidget(TooDooApp(coordinator: coordinator));
      await tester.pumpAndSettle();

      // Open Quiet Hours sheet and enable Quiet Hours.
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

      // Snooze both alarms at once via Snooze All +15m.
      await tester.tap(find.byKey(const Key('alarm_queue_snooze_all_15m')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('unified_alarm_queue_card')), findsNothing);
      expect(coordinator.scheduledReminders.length, 2);

      // Advance 15m -> both re-fire into unified card, then Done All clears both.
      clock.advance(const Duration(minutes: 15));
      await coordinator.fireDueReminders();
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('unified_alarm_queue_card')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('alarm_queue_done_all')));
      await tester.pumpAndSettle();

      expect(coordinator.dueReminders, isEmpty);
      expect(coordinator.scheduledReminders, isEmpty);
      expect(bridge.stoppedAlarmIds, containsAll([alarmA.id, alarmB.id]));
    },
  );

  testWidgets(
    'user configures Follow-Up Nag in + sheet, uses per-item queue buttons and Stop pill, and snoozing into Quiet Hours defers cleanly',
    (tester) async {
      final db = await AppDatabase.openForTesting(databaseFactoryFfiNoIsolate);
      addTearDown(db.close);

      final clock = FakeClock(DateTime(2026, 11, 29, 9, 0));
      final bridge = RecordingPlatformBridge();
      final coordinator = ReminderCoordinator(
        repository: SqliteReminderRepository(db),
        clock: clock,
        platformBridge: bridge,
      );
      await coordinator.initialize();

      await tester.pumpWidget(TooDooApp(coordinator: coordinator));
      await tester.pumpAndSettle();

      // Create reminder with Follow-Up Nag enabled in + sheet.
      await tester.tap(find.byKey(const Key('thumb_add_button')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('quick_create_title_field')),
        'verify invoice',
      );
      await tester.tap(find.byKey(const Key('alert_mode_alarm_button')));
      final nagSwitch = find.byKey(const Key('follow_up_nag_toggle'));
      await tester.ensureVisible(nagSwitch);
      await tester.tap(nagSwitch);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('follow_up_nag_minutes_field')),
        '5',
      );
      await tester.enterText(
        find.byKey(const Key('follow_up_nag_max_field')),
        '2',
      );
      await tester.tap(find.byKey(const Key('quick_create_save_button')));
      await tester.pumpAndSettle();

      final invoice = coordinator.scheduledReminders.single;
      expect(invoice.followUpNagMinutes, 5);
      expect(invoice.followUpNagMaxCount, 2);

      // Fire invoice Alarm + a second concurrent Alarm at 10:00.
      final second = await coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'backup db',
          triggerAt: DateTime(2026, 11, 29, 10, 0),
          alertMode: AlertMode.alarm,
        ),
      );
      clock.setNow(DateTime(2026, 11, 29, 10, 0));
      await coordinator.fireDueReminders();
      await tester.pumpAndSettle();

      // Complete second via per-item queue Done button -> remaining 1 drops out of unified queue.
      await tester.tap(find.byKey(Key('queue_done_${second.id}')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('unified_alarm_queue_card')), findsNothing);
      expect(find.byKey(Key('stop_alarm_${invoice.id}')), findsOneWidget);

      // Tap Stop pill on single ringing Alarm -> stops audio while keeping item Due.
      await tester.tap(find.byKey(Key('stop_alarm_${invoice.id}')));
      await tester.pumpAndSettle();
      expect(bridge.stoppedAlarmIds, contains(invoice.id));
      expect(coordinator.dueReminders.single.alarmRinging, isFalse);

      // Snooze during Quiet Hours with deferToEnd -> snooze wakeup deferred to Quiet Hours end.
      await coordinator.updateQuietHours(
        const QuietHoursConfig(
          enabled: true,
          startMinutes: 23 * 60,
          endMinutes: 7 * 60 + 30,
          alarmBehavior: QuietAlarmBehavior.downgradeToSilent,
          normalAndNagBehavior: QuietNormalAndNagBehavior.deferToEnd,
        ),
      );
      final snoozeTarget = await coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'late email',
          triggerAt: DateTime(2026, 11, 29, 22, 45),
          alertMode: AlertMode.normal,
        ),
      );
      clock.setNow(DateTime(2026, 11, 29, 22, 45));
      await coordinator.fireDueReminders();
      await coordinator.snoozeReminder(
        snoozeTarget.id,
        const Duration(minutes: 30), // 23:15 inside Quiet Hours
      );
      clock.setNow(DateTime(2026, 11, 29, 23, 15));
      await coordinator.fireDueReminders();

      final deferredSnooze = coordinator.scheduledReminders
          .firstWhere((r) => r.id == snoozeTarget.id);
      expect(deferredSnooze.state, ReminderState.snoozed);
      expect(deferredSnooze.snoozedUntil, DateTime(2026, 11, 30, 7, 30));
    },
  );
}
