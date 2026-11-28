import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:toodoo/src/app.dart';
import 'package:toodoo/src/application/reminder_coordinator.dart';
import 'package:toodoo/src/data/app_database.dart';
import 'package:toodoo/src/data/reminder_repository.dart';
import 'package:toodoo/src/domain/platform_contracts.dart';
import 'package:toodoo/src/domain/reminder.dart';
import 'package:toodoo/src/ui/toodoo_theme.dart';

import 'seam1_one_shot_reminder_test.dart' show FakeClock, RecordingPlatformBridge;

void main() {
  sqfliteFfiInit();

  Future<({ReminderCoordinator coordinator, FakeClock clock, RecordingPlatformBridge bridge})>
      pumpTooDooApp(WidgetTester tester, {DateTime? initialTime}) async {
    final db = await AppDatabase.openForTesting(databaseFactoryFfiNoIsolate);
    addTearDown(db.close);

    final clock = FakeClock(initialTime ?? DateTime(2026, 11, 29, 10, 0));
    final bridge = RecordingPlatformBridge();
    final coordinator = ReminderCoordinator(
      repository: SqliteReminderRepository(db),
      clock: clock,
      platformBridge: bridge,
      secureStorage: MemorySecureStorage(),
    );
    await coordinator.initialize();

    await tester.pumpWidget(TooDooApp(coordinator: coordinator));
    await tester.pumpAndSettle();
    return (coordinator: coordinator, clock: clock, bridge: bridge);
  }

  testWidgets(
    'applies low-glare charcoal palette and renders bottom thumb bar actions',
    (tester) async {
      await pumpTooDooApp(tester);

      final scaffold = tester.widget<Scaffold>(find.byType(Scaffold).first);
      expect(scaffold.backgroundColor, TooDooColors.canvas);
      expect(scaffold.backgroundColor, isNot(Colors.black));

      expect(find.text('History'), findsOneWidget);
      expect(find.text('Settings'), findsOneWidget);
      expect(find.text('Mic / AI'), findsOneWidget);
      expect(find.byIcon(Icons.add), findsOneWidget);
    },
  );

  testWidgets(
    'user creates one-shot reminder in + sheet, fires it to Due, snoozes +15m, and completes via Done',
    (tester) async {
      final env = await pumpTooDooApp(
        tester,
        initialTime: DateTime(2026, 11, 30, 14, 0),
      );

      await tester.tap(find.byKey(const Key('thumb_add_button')));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('quick_create_title_field')),
        'pay tarumt fees',
      );
      await tester.enterText(
        find.byKey(const Key('quick_create_notes_field')),
        'finance counter',
      );
      await tester.tap(find.byKey(const Key('alert_mode_alarm_button')));
      await tester.tap(find.byKey(const Key('sticky_toggle_switch')));
      await tester.tap(find.byKey(const Key('quick_create_save_button')));
      await tester.pumpAndSettle();

      expect(find.text('pay tarumt fees'), findsOneWidget);
      expect(env.coordinator.scheduledReminders.length, 1);
      expect(env.coordinator.dueReminders, isEmpty);
      expect(env.bridge.shownStickyNotifications, isEmpty);

      // Trigger reminder (default offset or chosen time: advance past scheduledAt).
      final scheduled = env.coordinator.scheduledReminders.single;
      env.clock.setNow(scheduled.scheduledAt);
      await env.coordinator.fireDueReminders();
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('due_section_header')), findsOneWidget);
      expect(env.coordinator.dueReminders.length, 1);
      expect(env.bridge.shownStickyNotifications.length, 1);

      // Tap inline +15m snooze button on Due card.
      await tester.tap(find.byKey(Key('snooze_15m_${scheduled.id}')));
      await tester.pumpAndSettle();

      expect(env.coordinator.dueReminders, isEmpty);
      expect(env.coordinator.scheduledReminders.single.state, ReminderState.snoozed);
      expect(env.bridge.canceledNotificationIds, [scheduled.id]);

      // Advance 15 minutes so snoozed reminder re-fires Due.
      env.clock.advance(const Duration(minutes: 15));
      await env.coordinator.fireDueReminders();
      await tester.pumpAndSettle();

      expect(env.coordinator.dueReminders.length, 1);

      // Tap inline Done button to mark Completed.
      await tester.tap(find.byKey(Key('done_button_${scheduled.id}')));
      await tester.pumpAndSettle();

      expect(env.coordinator.dueReminders, isEmpty);
      expect(env.coordinator.scheduledReminders, isEmpty);
      expect(find.text('pay tarumt fees'), findsNothing);
    },
  );

  testWidgets(
    'tapping a scheduled reminder opens quick-edit sheet and saves updated title',
    (tester) async {
      final env = await pumpTooDooApp(tester);

      final created = await env.coordinator.createOneShotReminder(
        title: 'old title',
        triggerAt: DateTime(2026, 11, 30, 15, 0),
        alertMode: AlertMode.normal,
        sticky: false,
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(Key('reminder_card_${created.id}')));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('quick_create_title_field')),
        'updated title',
      );
      await tester.tap(find.byKey(const Key('quick_create_save_button')));
      await tester.pumpAndSettle();

      expect(find.text('updated title'), findsOneWidget);
      expect(find.text('old title'), findsNothing);
    },
  );

  testWidgets(
    'validates empty title and supports +1h and Custom snooze durations on Due cards',
    (tester) async {
      final env = await pumpTooDooApp(
        tester,
        initialTime: DateTime(2026, 11, 30, 12, 0),
      );

      await tester.tap(find.byKey(const Key('thumb_add_button')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('quick_create_save_button')));
      await tester.pumpAndSettle();
      expect(find.text('Enter a reminder title'), findsOneWidget);

      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();

      final r = await env.coordinator.createOneShotReminder(
        title: 'submit report',
        triggerAt: DateTime(2026, 11, 30, 12, 5),
      );
      env.clock.setNow(DateTime(2026, 11, 30, 12, 5));
      await env.coordinator.fireDueReminders();
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(Key('snooze_1h_${r.id}')));
      await tester.pumpAndSettle();
      expect(
        env.coordinator.scheduledReminders.single.snoozedUntil,
        DateTime(2026, 11, 30, 13, 5),
      );

      env.clock.setNow(DateTime(2026, 11, 30, 13, 5));
      await env.coordinator.fireDueReminders();
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(Key('snooze_custom_${r.id}')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('custom_snooze_minutes_field')),
        '45',
      );
      await tester.tap(find.byKey(const Key('custom_snooze_confirm_button')));
      await tester.pumpAndSettle();

      expect(
        env.coordinator.scheduledReminders.single.snoozedUntil,
        DateTime(2026, 11, 30, 13, 50),
      );
    },
  );
}
