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
    'Archive stops triggers/nags/Sticky while keeping Occurrences and History; Delete + Undo restores state; 7-day maintenance purges expired Trash',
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

      // Recurring schedule completes 1 occurrence, fires 2nd Due+Sticky+Nag, then gets Archived.
      final rec = await coordinator.createRecurringSchedule(
        RecurringScheduleInput(
          title: 'stretch break',
          firstTriggerAt: DateTime(2026, 11, 29, 10, 0),
          rule: const ScheduleRule(
            intervalValue: 1,
            intervalUnit: IntervalUnit.hours,
          ),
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

      final archived = await coordinator.archiveReminder(rec.id);
      expect(archived.state, ReminderState.archived);
      expect(coordinator.dueReminders, isEmpty);
      expect(coordinator.recurringSchedules, isEmpty);
      expect(bridge.canceledTriggerIds, contains(rec.id));
      expect(bridge.canceledNotificationIds, contains(rec.id));

      final historyItems = await coordinator.loadHistory();
      expect(historyItems.archivedOrCompletedReminders.single.id, rec.id);
      expect(historyItems.completedOccurrences.length, 1);

      // Delete a scheduled one-shot, then restore via Undo -> re-schedules trigger.
      final oneShot = await coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'call bank',
          triggerAt: DateTime(2026, 11, 30, 14, 0),
          sticky: true,
        ),
      );
      final deleted = await coordinator.deleteReminder(oneShot.id);
      expect(deleted.state, ReminderState.deleted);
      expect(deleted.deletedAt, DateTime(2026, 11, 29, 11, 0));
      expect(coordinator.scheduledReminders, isEmpty);
      expect(bridge.canceledTriggerIds, contains(oneShot.id));

      final restored = await coordinator.restoreReminder(oneShot.id);
      expect(restored.state, ReminderState.scheduled);
      expect(restored.deletedAt, isNull);
      expect(coordinator.scheduledReminders.single.id, oneShot.id);
      expect(bridge.scheduledTriggers.last.reminderId, oneShot.id);

      // Delete again and advance clock by 7 days -> purged permanently from SQLite.
      await coordinator.deleteReminder(oneShot.id);
      clock.advance(const Duration(days: 7));
      await coordinator.purgeExpiredTrash();

      expect(await coordinator.loadTrash(), isEmpty);
      expect(await repo.findById(oneShot.id), isNull);
    },
  );

  testWidgets(
    'UI supports Delete with Undo snackbar, Archive, History timeline, and Trash Restore/Delete Forever',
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

      // Delete toDeleteForTrash without Undo so it stays in Trash.
      await tester.tap(find.byKey(Key('reminder_card_${toDeleteForTrash.id}')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('edit_delete_button')));
      await tester.pumpAndSettle();

      // Navigate to History & Trash screen via bottom thumb bar.
      await tester.tap(find.byKey(const Key('thumb_history_button')));
      await tester.pumpAndSettle();

      // History shows completed 'pay tarumt fees', archived 'buy groceries', and completed Occurrence 'water plants'.
      expect(find.text('pay tarumt fees'), findsOneWidget);
      expect(find.text('buy groceries'), findsOneWidget);
      expect(find.text('water plants'), findsOneWidget);
      expect(find.text('OCCURRENCE'), findsOneWidget);

      // Delete completed item from History to test Trash Restore, then purge 'old note'.
      await tester.tap(find.byKey(Key('history_delete_${completedOneShot.id}')));
      await tester.pumpAndSettle();

      // Switch to Trash tab -> restore 'pay tarumt fees' back to History, purge 'old note'.
      await tester.tap(find.byKey(const Key('trash_tab')));
      await tester.pumpAndSettle();
      expect(find.text('old note'), findsOneWidget);
      expect(find.text('pay tarumt fees'), findsOneWidget);

      await tester.tap(find.byKey(Key('trash_restore_${completedOneShot.id}')));
      await tester.pumpAndSettle();
      expect(find.text('pay tarumt fees'), findsNothing);

      await tester.tap(find.byKey(Key('trash_purge_${toDeleteForTrash.id}')));
      await tester.pumpAndSettle();
      expect(find.text('old note'), findsNothing);

      await tester.tap(find.byKey(const Key('history_tab')));
      await tester.pumpAndSettle();
      expect(find.text('pay tarumt fees'), findsOneWidget);
    },
  );
}
