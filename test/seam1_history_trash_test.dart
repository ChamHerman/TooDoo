import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:toodoo/src/app.dart';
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
    'Archive rejects non-active states and stops triggers/nags/Sticky while keeping Occurrences; Delete hides Occurrences from History until Restore; periodic and startup maintenance removes >=7d Trash',
    () async {
      final db = await AppDatabase.openForTesting(databaseFactoryFfi);
      addTearDown(db.close);

      final clock = FakeClock(DateTime(2026, 11, 29, 9, 0));
      final bridge = RecordingPlatformBridge();
      final repo = SqliteReminderRepository(db);
      final coordinator = ReminderCoordinator(
        repository: repo,
        clock: clock,
        platformBridge: bridge,
      );
      await coordinator.initialize();

      // Completed Countdown enters History automatically.
      final countdown = await coordinator.createCountdownReminder(
        const CountdownReminderInput(
          title: 'steep tea',
          offset: Duration(minutes: 5),
        ),
      );
      clock.advance(const Duration(minutes: 5));
      await coordinator.fireDueReminders();
      await coordinator.completeReminder(countdown.id);
      await expectLater(
        () => coordinator.archiveReminder(countdown.id),
        throwsStateError,
      );

      // Recurring schedule completes 1 Occurrence, fires 2nd Due+Sticky+Alarm+Nag, then Delete+Undo.
      final rec = await coordinator.createRecurringSchedule(
        RecurringScheduleInput(
          title: 'stretch break',
          firstTriggerAt: DateTime(2026, 11, 29, 10, 0),
          rule: const ScheduleRule(
            intervalValue: 1,
            intervalUnit: IntervalUnit.hours,
          ),
          alertMode: AlertMode.alarm,
          sticky: true,
          followUpNag: const FollowUpNagConfig(intervalMinutes: 10),
        ),
      );
      clock.setNow(DateTime(2026, 11, 29, 10, 0));
      await coordinator.fireDueReminders();
      await coordinator.completeReminder(rec.id);

      clock.setNow(DateTime(2026, 11, 29, 11, 0));
      await coordinator.fireDueReminders();
      expect(coordinator.dueReminders.single.id, rec.id);

      // Deleting Due reminder hides its Occurrences from History and stops nags/Sticky/Alarm.
      await coordinator.deleteReminder(rec.id);
      expect(coordinator.dueReminders, isEmpty);
      expect((await coordinator.loadHistory()).completedOccurrences, isEmpty);
      expect(bridge.stoppedAlarmIds, contains(rec.id));
      expect(bridge.canceledNotificationIds, contains(rec.id));

      // Restoring Due reminder re-presents Sticky+Alarm, restores Occurrences in History, and resumes Follow-Up Nag.
      final restoredDue = await coordinator.restoreReminder(rec.id);
      expect(restoredDue?.state, ReminderState.due);
      expect((await coordinator.loadHistory()).completedOccurrences.length, 1);
      expect(bridge.shownStickyNotifications.length, 3);
      expect(bridge.startedAlarmIds.length, 3);

      // Double-calling restore is idempotent and does not corrupt state.
      final secondRestore = await coordinator.restoreReminder(rec.id);
      expect(secondRestore?.state, ReminderState.due);

      // Follow-Up Nag still fires 10 minutes after restore.
      clock.advance(const Duration(minutes: 10));
      await coordinator.fireDueReminders();
      expect(bridge.sentFollowUpNags.single.reminderId, rec.id);

      // Archive stops triggers/nags/Sticky while keeping Occurrences and History.
      final archived = await coordinator.archiveReminder(rec.id);
      expect(archived.state, ReminderState.archived);
      expect(coordinator.dueReminders, isEmpty);
      expect(coordinator.recurringSchedules, isEmpty);

      final history = await coordinator.loadHistory();
      expect(
        history.archivedOrCompletedReminders.map((r) => r.id),
        containsAll([countdown.id, rec.id]),
      );
      expect(history.completedOccurrences.length, 1);

      // Delete item; verify <7d stays in Trash across maintenance, >=7d is removed via initialize/periodic maintenance.
      final oneShot = await coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'call bank',
          triggerAt: DateTime(2026, 12, 10, 14, 0),
        ),
      );
      await coordinator.deleteReminder(oneShot.id);

      clock.advance(const Duration(days: 6, hours: 23));
      await coordinator.runPeriodicMaintenance();
      expect((await coordinator.loadTrash()).single.id, oneShot.id);

      clock.advance(const Duration(hours: 1));
      final reloaded = ReminderCoordinator(
        repository: repo,
        clock: clock,
        platformBridge: bridge,
      );
      await reloaded.initialize();
      expect(await reloaded.loadTrash(), isEmpty);
      expect(await repo.findById(oneShot.id), isNull);
    },
  );

  testWidgets(
    'UI supports Delete with Undo snackbar, Archive, unified chronological History timeline, and Trash Restore/Delete Forever',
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

      final completedOneShot = await coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'pay tarumt fees',
          triggerAt: DateTime(2026, 11, 29, 9, 30),
        ),
      );
      clock.setNow(DateTime(2026, 11, 29, 9, 30));
      await coordinator.fireDueReminders();
      await coordinator.completeReminder(completedOneShot.id);

      final activeItem = await coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'buy groceries',
          triggerAt: DateTime(2026, 11, 29, 18, 0),
        ),
      );
      final toDeleteForTrash = await coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'old note',
          triggerAt: DateTime(2026, 11, 29, 19, 0),
        ),
      );
      final recForHistory = await coordinator.createRecurringSchedule(
        RecurringScheduleInput(
          title: 'water plants',
          firstTriggerAt: DateTime(2026, 11, 29, 9, 45),
          rule: const ScheduleRule(
            intervalValue: 1,
            intervalUnit: IntervalUnit.days,
          ),
        ),
      );
      clock.setNow(DateTime(2026, 11, 29, 9, 45));
      await coordinator.fireDueReminders();
      await coordinator.completeReminder(recForHistory.id);

      await tester.pumpWidget(TooDooApp(coordinator: coordinator));
      await tester.pumpAndSettle();

      // Open activeItem in edit sheet -> Delete -> Undo restores it.
      await tester.tap(find.byKey(Key('reminder_card_${activeItem.id}')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('edit_delete_button')));
      await tester.pumpAndSettle();

      expect(find.text('buy groceries'), findsNothing);
      expect(find.text('Undo'), findsOneWidget);
      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle();
      expect(find.text('buy groceries'), findsOneWidget);

      // Archive activeItem via edit sheet -> disappears from active Home list.
      await tester.tap(find.byKey(Key('reminder_card_${activeItem.id}')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('edit_archive_button')));
      await tester.pumpAndSettle();
      expect(find.text('buy groceries'), findsNothing);

      // Delete activeItem via coordinator to also test Trash Restore button in UI, and delete toDeleteForTrash.
      await tester.tap(find.byKey(Key('reminder_card_${toDeleteForTrash.id}')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('edit_delete_button')));
      await tester.pumpAndSettle();
      await coordinator.deleteReminder(completedOneShot.id);

      // Navigate to History & Trash screen via bottom thumb bar.
      await tester.tap(find.byKey(const Key('thumb_history_button')));
      await tester.pumpAndSettle();

      // History shows archived 'buy groceries' and Occurrence 'water plants' (completedOneShot is in Trash).
      expect(find.text('buy groceries'), findsOneWidget);
      expect(find.text('water plants'), findsOneWidget);
      expect(find.text('OCCURRENCE'), findsOneWidget);
      expect(find.text('pay tarumt fees'), findsNothing);

      // Switch to Trash tab -> restore 'pay tarumt fees', delete 'old note' forever.
      await tester.tap(find.byKey(const Key('trash_tab')));
      await tester.pumpAndSettle();
      expect(find.text('old note'), findsOneWidget);
      expect(find.text('pay tarumt fees'), findsOneWidget);

      await tester.tap(find.byKey(Key('trash_restore_${completedOneShot.id}')));
      await tester.pumpAndSettle();
      expect(find.text('pay tarumt fees'), findsNothing);

      await tester.tap(
        find.byKey(Key('trash_delete_forever_${toDeleteForTrash.id}')),
      );
      await tester.pumpAndSettle();
      expect(find.text('old note'), findsNothing);

      await tester.tap(find.byKey(const Key('history_tab')));
      await tester.pumpAndSettle();
      expect(find.text('pay tarumt fees'), findsOneWidget);
    },
  );
}
