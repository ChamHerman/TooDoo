import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:toodoo/src/app.dart';
import 'package:toodoo/src/application/reminder_coordinator.dart';
import 'package:toodoo/src/data/app_database.dart';
import 'package:toodoo/src/data/reminder_repository.dart';
import 'package:toodoo/src/domain/app_preferences.dart';
import 'package:toodoo/src/domain/offline_quick_parser.dart';
import 'package:toodoo/src/domain/reminder.dart';
import 'package:toodoo/src/domain/schedule_rule.dart';

import 'seam1_one_shot_reminder_test.dart';

Future<_AssistantHarness> _createHarness(DateTime initialNow) async {
  sqfliteFfiInit();
  final db = await AppDatabase.openForTesting(databaseFactoryFfiNoIsolate);
  final clock = FakeClock(initialNow);
  final bridge = RecordingPlatformBridge();
  final coordinator = ReminderCoordinator(
    repository: SqliteReminderRepository(db),
    clock: clock,
    platformBridge: bridge,
  );
  await coordinator.initialize();
  return _AssistantHarness(
    db: db,
    clock: clock,
    bridge: bridge,
    coordinator: coordinator,
  );
}

class _AssistantHarness {
  _AssistantHarness({
    required this.db,
    required this.clock,
    required this.bridge,
    required this.coordinator,
  });

  final Database db;
  final FakeClock clock;
  final RecordingPlatformBridge bridge;
  final ReminderCoordinator coordinator;

  Future<void> dispose() async {
    coordinator.dispose();
    await db.close();
  }
}

void main() {
  test('OfflineQuickParser deterministically parses Countdowns, Recurring Schedules, and time-of-day Reminders with zero network calls', () {
    final now = DateTime(2026, 11, 30, 10, 0);
    const defaults = AppPreferences();

    // 1. Minute Countdown shortcut
    final minCountdown = OfflineQuickParser.parse(
      'pay fees in 20m sticky',
      now: now,
      defaults: defaults,
    );
    expect(minCountdown.draft, isNotNull);
    expect(minCountdown.draft!.kind, ReminderKind.countdown);
    expect(minCountdown.draft!.title, 'Pay fees');
    expect(minCountdown.draft!.countdownOffset, const Duration(minutes: 20));
    expect(minCountdown.draft!.sticky, isTrue);

    // 2. Hour Recurring Schedule shortcut with Alarm Alert Mode
    final recurring = OfflineQuickParser.parse(
      'stretch every 2h alarm',
      now: now,
      defaults: defaults,
    );
    expect(recurring.draft, isNotNull);
    expect(recurring.draft!.kind, ReminderKind.recurring);
    expect(recurring.draft!.title, 'Stretch');
    expect(recurring.draft!.scheduleRule!.intervalValue, 2);
    expect(recurring.draft!.scheduleRule!.intervalUnit, IntervalUnit.hours);
    expect(recurring.draft!.alertMode, AlertMode.alarm);

    // 3. Time-of-day One-Shot Reminder shortcut (rolls past time to tomorrow cleanly)
    final evening = OfflineQuickParser.parse(
      'call mom at 8pm',
      now: now,
      defaults: defaults,
    );
    expect(evening.draft, isNotNull);
    expect(evening.draft!.kind, ReminderKind.oneShotDatetime);
    expect(evening.draft!.title, 'Call mom');
    expect(evening.draft!.triggerAt, DateTime(2026, 11, 30, 20, 0));

    final rolledMorning = OfflineQuickParser.parse(
      'remind me to take vitamins at 8am',
      now: now,
      defaults: defaults,
    );
    expect(rolledMorning.draft!.triggerAt, DateTime(2026, 12, 1, 8, 0));
    expect(rolledMorning.draft!.title, 'Take vitamins');

    // 4. Unrecognized complex phrase returns null draft cleanly for "Refine with AI" escalation.
    final unmatched = OfflineQuickParser.parse(
      'remind me pay tarumt fees before exam week',
      now: now,
      defaults: defaults,
    );
    expect(unmatched.draft, isNull);
  });

  testWidgets(
    'Mic / AI opens Assistant sheet, respects Cancel, edits prompt before Confirm, and routes Edit in Sheet cleanly',
    (tester) async {
      final harness = await _createHarness(DateTime(2026, 11, 30, 10, 0));
      addTearDown(harness.dispose);

      await tester.pumpWidget(TooDooApp(coordinator: harness.coordinator));
      await tester.pumpAndSettle();

      // Open Assistant sheet from Mic / AI thumb bar button.
      await tester.tap(find.text('Mic / AI'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('assistant_sheet')), findsOneWidget);

      // Enter shortcut, preview Confirmation Card, then tap Cancel -> nothing persisted.
      await tester.enterText(
        find.byKey(const Key('assistant_prompt_field')),
        'check tea in 15m',
      );
      await tester.tap(find.byKey(const Key('assistant_parse_button')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('assistant_confirmation_card')),
        findsOneWidget,
      );
      expect(find.text('Check tea'), findsOneWidget);

      await tester.tap(find.byKey(const Key('confirmation_cancel_button')));
      await tester.pumpAndSettle();
      expect(harness.coordinator.scheduledReminders, isEmpty);
      expect(harness.bridge.scheduledTriggers, isEmpty);

      // Edit the prompt text before confirming -> Confirm persists Countdown & schedules trigger.
      await tester.enterText(
        find.byKey(const Key('assistant_prompt_field')),
        'pay TAR UMT fees in 20m alarm',
      );
      await tester.tap(find.byKey(const Key('assistant_parse_button')));
      await tester.pumpAndSettle();
      expect(find.text('Pay TAR UMT fees'), findsOneWidget);

      await tester.tap(find.byKey(const Key('confirmation_confirm_button')));
      await tester.pumpAndSettle();

      expect(harness.coordinator.scheduledReminders.length, 1);
      final saved = harness.coordinator.scheduledReminders.single;
      expect(saved.title, 'Pay TAR UMT fees');
      expect(saved.kind, ReminderKind.countdown);
      expect(saved.alertMode, AlertMode.alarm);
      expect(saved.scheduledAt, DateTime(2026, 11, 30, 10, 20));
      expect(harness.bridge.scheduledTriggers.length, 1);

      // Open Assistant again, parse a Recurring Schedule, and hand off via "Edit in Sheet" without duplicating.
      await tester.tap(find.text('Mic / AI'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('assistant_prompt_field')),
        'stretch every 2h',
      );
      await tester.tap(find.byKey(const Key('assistant_parse_button')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('confirmation_edit_sheet_button')));
      await tester.pumpAndSettle();

      // QuickCreateSheet is pre-filled cleanly and still has NOT written a duplicate record yet.
      expect(find.text('NEW REMINDER'), findsOneWidget);
      expect(find.text('Stretch'), findsOneWidget);
      expect(harness.coordinator.scheduledReminders.length, 1);

      final saveBtn = find.byKey(const Key('quick_create_save_button'));
      await tester.ensureVisible(saveBtn);
      await tester.tap(saveBtn);
      await tester.pumpAndSettle();

      expect(harness.coordinator.scheduledReminders.length, 1);
      expect(harness.coordinator.recurringSchedules.length, 1);
      final rec = harness.coordinator.recurringSchedules.single;
      expect(rec.title, 'Stretch');
      expect(rec.scheduleRule!.intervalValue, 2);
      expect(rec.scheduleRule!.intervalUnit, IntervalUnit.hours);
    },
  );
}
