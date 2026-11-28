import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:toodoo/src/app.dart';
import 'package:toodoo/src/application/reminder_coordinator.dart';
import 'package:toodoo/src/data/app_database.dart';
import 'package:toodoo/src/data/reminder_repository.dart';
import 'package:toodoo/src/domain/reminder.dart';
import 'package:toodoo/src/ui/toodoo_theme.dart';

import 'seam1_one_shot_reminder_test.dart'
    show FakeClock, RecordingPlatformBridge;

void main() {
  sqfliteFfiInit();

  Future<
    ({
      ReminderCoordinator coordinator,
      FakeClock clock,
      RecordingPlatformBridge bridge,
    })
  >
  pumpTooDooApp(WidgetTester tester, {DateTime? initialTime}) async {
    final db = await AppDatabase.openForTesting(databaseFactoryFfiNoIsolate);
    addTearDown(db.close);

    final clock = FakeClock(initialTime ?? DateTime(2026, 11, 29, 10, 0));
    final bridge = RecordingPlatformBridge();
    final coordinator = ReminderCoordinator(
      repository: SqliteReminderRepository(db),
      clock: clock,
      platformBridge: bridge,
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
    'user creates reminder with date/time picker, sees live Due transition on tick, snoozes +15m, and completes via Done',
    (tester) async {
      final env = await pumpTooDooApp(
        tester,
        initialTime: DateTime(2026, 11, 29, 10, 0),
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

      // Exercise Pick Date (select Nov 30) and Pick Time dialogs.
      await tester.tap(find.byKey(const Key('pick_date_button')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('30'));
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('pick_time_button')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();

      final stampLabel = tester.widget<Text>(
        find.byKey(const Key('quick_create_timestamp_label')),
      );
      expect(stampLabel.data, '2026-11-30 11:00');

      await tester.tap(find.byKey(const Key('alert_mode_alarm_button')));
      await tester.tap(find.byKey(const Key('sticky_toggle_switch')));
      await tester.tap(find.byKey(const Key('quick_create_save_button')));
      await tester.pumpAndSettle();

      expect(find.text('pay tarumt fees'), findsOneWidget);
      expect(env.coordinator.scheduledReminders.length, 1);
      expect(env.coordinator.dueReminders, isEmpty);
      expect(env.bridge.shownStickyNotifications, isEmpty);

      // Advance clock and let HomeScreen's periodic timer fire it live.
      final scheduled = env.coordinator.scheduledReminders.single;
      env.clock.setNow(scheduled.scheduledAt);
      await tester.pump(const Duration(seconds: 30));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('due_section_header')), findsOneWidget);
      expect(env.coordinator.dueReminders.length, 1);
      expect(env.bridge.shownStickyNotifications.length, 1);

      // Tap inline +15m snooze button on Due card.
      await tester.tap(find.byKey(Key('snooze_15m_${scheduled.id}')));
      await tester.pumpAndSettle();

      expect(env.coordinator.dueReminders, isEmpty);
      expect(
        env.coordinator.scheduledReminders.single.state,
        ReminderState.snoozed,
      );
      expect(env.bridge.canceledNotificationIds, [scheduled.id]);

      // Advance 15 minutes so snoozed reminder re-fires Due on tick.
      env.clock.advance(const Duration(minutes: 15));
      await tester.pump(const Duration(seconds: 30));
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
    'editing a Snoozed reminder pre-fills snoozedUntil and saves updated fields',
    (tester) async {
      final env = await pumpTooDooApp(
        tester,
        initialTime: DateTime(2026, 11, 29, 10, 0),
      );

      final created = await env.coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'old title',
          triggerAt: DateTime(2026, 11, 29, 11, 0),
          alertMode: AlertMode.normal,
          sticky: false,
        ),
      );
      env.clock.setNow(DateTime(2026, 11, 29, 11, 0));
      await env.coordinator.fireDueReminders();
      await env.coordinator.snoozeReminder(
        created.id,
        const Duration(minutes: 30),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(Key('reminder_card_${created.id}')));
      await tester.pumpAndSettle();

      final stampLabel = tester.widget<Text>(
        find.byKey(const Key('quick_create_timestamp_label')),
      );
      expect(stampLabel.data, '2026-11-29 11:30');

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
    'validates empty title and past date/time, and supports +1h and Custom snooze durations',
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

      await tester.enterText(
        find.byKey(const Key('quick_create_title_field')),
        'submit report',
      );
      // Advance fake clock past default +1h so the chosen timestamp is in the past.
      env.clock.advance(const Duration(hours: 2));
      await tester.tap(find.byKey(const Key('quick_create_save_button')));
      await tester.pumpAndSettle();
      expect(find.text('Choose a future date and time'), findsOneWidget);

      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();

      final r = await env.coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'submit report',
          triggerAt: DateTime(2026, 11, 30, 14, 5),
        ),
      );
      env.clock.setNow(DateTime(2026, 11, 30, 14, 5));
      await env.coordinator.fireDueReminders();
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(Key('snooze_1h_${r.id}')));
      await tester.pumpAndSettle();
      expect(
        env.coordinator.scheduledReminders.single.snoozedUntil,
        DateTime(2026, 11, 30, 15, 5),
      );

      env.clock.setNow(DateTime(2026, 11, 30, 15, 5));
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
        DateTime(2026, 11, 30, 15, 50),
      );
    },
  );
}
