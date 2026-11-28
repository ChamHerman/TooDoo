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
    'user creates Countdown via 15m chip, creates custom hour Countdown, and edits without duplicating',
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

      expect(env.coordinator.scheduledReminders.length, 1);
      final tea = env.coordinator.scheduledReminders.single;
      expect(tea.kind, ReminderKind.countdown);
      expect(tea.scheduledAt, DateTime(2026, 11, 29, 10, 15));

      // Edit existing Countdown using Hours unit (2H -> 12:00).
      await tester.tap(find.byKey(Key('reminder_card_${tea.id}')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('countdown_unit_hr')));
      await tester.enterText(
        find.byKey(const Key('countdown_custom_minutes_field')),
        '2',
      );
      await tester.tap(find.byKey(const Key('quick_create_save_button')));
      await tester.pumpAndSettle();

      expect(env.coordinator.scheduledReminders.length, 1);
      expect(
        env.coordinator.scheduledReminders.single.scheduledAt,
        DateTime(2026, 11, 29, 12, 0),
      );
    },
  );

  testWidgets(
    'validates <1 interval rejection, shows <5m warning on 1m boundary, hides warning at 5m, and displays Missed x2 on fired Due card',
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

      // 0 minutes is rejected.
      await tester.enterText(
        find.byKey(const Key('recurring_interval_value_field')),
        '0',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('quick_create_save_button')));
      await tester.pumpAndSettle();
      expect(find.text('Interval must be at least 1'), findsOneWidget);

      // 5 minutes clears the <5m warning.
      await tester.enterText(
        find.byKey(const Key('recurring_interval_value_field')),
        '5',
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('short_interval_warning_banner')),
        findsNothing,
      );

      // 1 minute boundary shows the <5m warning and saves cleanly.
      await tester.enterText(
        find.byKey(const Key('recurring_interval_value_field')),
        '1',
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('short_interval_warning_banner')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('quick_create_save_button')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('recurring_section_header')), findsOneWidget);
      expect(find.text('EVERY 1M'), findsOneWidget);

      // Fire 10:01 and coalesce 10:02; Due card shows original fired 10:01 + Missed x2.
      final rec = env.coordinator.recurringSchedules.single;
      env.clock.setNow(rec.scheduledAt);
      await env.coordinator.fireDueReminders();
      env.clock.advance(const Duration(minutes: 1));
      await env.coordinator.fireDueReminders();
      await tester.pumpAndSettle();

      expect(find.text('MISSED ×2'), findsOneWidget);
      expect(find.text('2026-11-29 10:01'), findsOneWidget);
    },
  );

  testWidgets(
    'HomeScreen displays Active Hours badge for recurring schedules',
    (tester) async {
      final env = await pumpApp(tester);
      await env.coordinator.createRecurringSchedule(
        RecurringScheduleInput(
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
