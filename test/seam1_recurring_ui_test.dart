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

  Future<
    ({
      ReminderCoordinator coordinator,
      FakeClock clock,
      RecordingPlatformBridge bridge,
    })
  >
  pumpApp(WidgetTester tester, {DateTime? initialTime}) async {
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
    'user creates Countdown via 15m chip in + sheet and sees it in Scheduled',
    (tester) async {
      final env = await pumpApp(tester);

      await tester.tap(find.byKey(const Key('thumb_add_button')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('kind_countdown_tab')));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('quick_create_title_field')),
        'brew tea',
      );
      await tester.tap(find.byKey(const Key('countdown_chip_15m')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('quick_create_save_button')));
      await tester.pumpAndSettle();

      expect(find.text('brew tea'), findsOneWidget);
      expect(
        env.coordinator.scheduledReminders.single.kind,
        ReminderKind.countdown,
      );
      expect(
        env.coordinator.scheduledReminders.single.scheduledAt,
        DateTime(2026, 11, 29, 10, 15),
      );
    },
  );

  testWidgets(
    'user sees <5m battery warning when setting 2m recurring schedule, sees Recurring section, and sees Missed x2 badge',
    (tester) async {
      final env = await pumpApp(tester);

      await tester.tap(find.byKey(const Key('thumb_add_button')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('kind_recurring_tab')));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('quick_create_title_field')),
        'stretch',
      );
      await tester.enterText(
        find.byKey(const Key('recurring_interval_value_field')),
        '2',
      );
      await tester.pumpAndSettle();

      // Selecting < 5 minutes surfaces the battery/cadence warning.
      expect(
        find.byKey(const Key('short_interval_warning_banner')),
        findsOneWidget,
      );

      // Save 2m recurring schedule.
      await tester.tap(find.byKey(const Key('quick_create_save_button')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('recurring_section_header')), findsOneWidget);
      expect(find.text('EVERY 2M'), findsOneWidget);

      // Fire initial + second overlapping occurrence to verify Missed x2 badge.
      final rec = env.coordinator.recurringReminders.single;
      env.clock.setNow(rec.scheduledAt);
      await env.coordinator.fireDueReminders();
      env.clock.advance(const Duration(minutes: 2));
      await env.coordinator.fireDueReminders();
      await tester.pumpAndSettle();

      expect(find.text('MISSED ×2'), findsOneWidget);
    },
  );

  testWidgets(
    'HomeScreen displays Active Hours badge for recurring schedules',
    (tester) async {
      final env = await pumpApp(tester);
      await env.coordinator.createRecurringReminder(
        RecurringReminderInput(
          title: 'drink water',
          firstTriggerAt: DateTime(2026, 11, 29, 11, 0),
          rule: const ScheduleRule(
            intervalValue: 2,
            intervalUnit: IntervalUnit.hours,
            activeHoursStartMinutes: 8 * 60,
            activeHoursEndMinutes: 22 * 60,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('recurring_section_header')), findsOneWidget);
      expect(find.text('EVERY 2H'), findsOneWidget);
      expect(find.text('08:00-22:00'), findsOneWidget);
    },
  );
}
