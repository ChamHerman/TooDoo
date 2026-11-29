import 'dart:io';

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

class _ForbidHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    throw StateError('Offline Quick-Parser must never create HTTP connections');
  }
}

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
  test('OfflineQuickParser deterministically parses Countdowns, Recurring Schedules, tomorrow/HH:MM Reminders, and protects title nouns with zero HTTP calls', () {
    HttpOverrides.runZoned(() {
      final now = DateTime(2026, 11, 30, 10, 0);
      const defaults = AppPreferences();

      // 1. Minute and hour Countdowns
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

      final hourCountdown = OfflineQuickParser.parse(
        'check oven in 1h as an alarm',
        now: now,
        defaults: defaults,
      );
      expect(hourCountdown.draft!.kind, ReminderKind.countdown);
      expect(hourCountdown.draft!.title, 'Check oven');
      expect(hourCountdown.draft!.countdownOffset, const Duration(hours: 1));
      expect(hourCountdown.draft!.alertMode, AlertMode.alarm);

      // 2. Minute and hour Recurring Schedules
      final minRecurring = OfflineQuickParser.parse(
        'drink water every 15m',
        now: now,
        defaults: defaults,
      );
      expect(minRecurring.draft!.kind, ReminderKind.recurring);
      expect(minRecurring.draft!.title, 'Drink water');
      expect(minRecurring.draft!.scheduleRule!.intervalValue, 15);
      expect(
        minRecurring.draft!.scheduleRule!.intervalUnit,
        IntervalUnit.minutes,
      );

      final hourRecurring = OfflineQuickParser.parse(
        'stretch every 2h alarm',
        now: now,
        defaults: defaults,
      );
      expect(hourRecurring.draft!.kind, ReminderKind.recurring);
      expect(hourRecurring.draft!.title, 'Stretch');
      expect(hourRecurring.draft!.scheduleRule!.intervalValue, 2);
      expect(
        hourRecurring.draft!.scheduleRule!.intervalUnit,
        IntervalUnit.hours,
      );
      expect(hourRecurring.draft!.alertMode, AlertMode.alarm);

      // 3. Time-of-day HH:MM, 12h, bare "tomorrow", and elapsed "today" rejection
      final evening = OfflineQuickParser.parse(
        'call mom at 8pm',
        now: now,
        defaults: defaults,
      );
      expect(evening.draft!.kind, ReminderKind.oneShotDatetime);
      expect(evening.draft!.title, 'Call mom');
      expect(evening.draft!.triggerAt, DateTime(2026, 11, 30, 20, 0));

      final twentyFourHour = OfflineQuickParser.parse(
        'team sync at 14:30',
        now: now,
        defaults: defaults,
      );
      expect(twentyFourHour.draft!.title, 'Team sync');
      expect(twentyFourHour.draft!.triggerAt, DateTime(2026, 11, 30, 14, 30));

      final bareTomorrow = OfflineQuickParser.parse(
        'call mom tomorrow',
        now: now,
        defaults: defaults,
      );
      expect(bareTomorrow.draft!.title, 'Call mom');
      expect(bareTomorrow.draft!.triggerAt, DateTime(2026, 12, 1, 9, 0));

      final tomorrowMorning = OfflineQuickParser.parse(
        'pay rent tomorrow at 7:45am',
        now: now,
        defaults: defaults,
      );
      expect(tomorrowMorning.draft!.title, 'Pay rent');
      expect(tomorrowMorning.draft!.triggerAt, DateTime(2026, 12, 1, 7, 45));

      final pastToday = OfflineQuickParser.parse(
        'take medicine at 8am today',
        now: now,
        defaults: defaults,
      );
      expect(pastToday.draft, isNull);
      expect(pastToday.hint, contains('already passed'));

      // 4. Mid-title nouns ("engagement ring", "car alarm", "sticky notes") are NOT stripped as AlertMode/Sticky flags.
      final ringTitle = OfflineQuickParser.parse(
        'buy engagement ring at 8pm',
        now: now,
        defaults: defaults,
      );
      expect(ringTitle.draft!.title, 'Buy engagement ring');
      expect(ringTitle.draft!.alertMode, AlertMode.normal);

      final alarmTitle = OfflineQuickParser.parse(
        'fix car alarm in 20m',
        now: now,
        defaults: defaults,
      );
      expect(alarmTitle.draft!.title, 'Fix car alarm');
      expect(alarmTitle.draft!.alertMode, AlertMode.normal);

      final stickyNotesTitle = OfflineQuickParser.parse(
        'buy sticky notes at 5pm',
        now: now,
        defaults: defaults,
      );
      expect(stickyNotesTitle.draft!.title, 'Buy sticky notes');
      expect(stickyNotesTitle.draft!.sticky, isFalse);

      // 5. Unrecognized complex phrase returns null draft cleanly.
      final unmatched = OfflineQuickParser.parse(
        'remind me pay tarumt fees before exam week',
        now: now,
        defaults: defaults,
      );
      expect(unmatched.draft, isNull);
    }, createHttpClient: _ForbidHttpOverrides().createHttpClient);
  });

  testWidgets(
    'Mic / AI Assistant sheet respects Cancel, clears stale card on prompt edit, syncs Confirmation Card toggles, and routes Edit in Sheet cleanly',
    (tester) async {
      final harness = await _createHarness(DateTime(2026, 11, 30, 10, 0));
      addTearDown(harness.dispose);

      await tester.pumpWidget(TooDooApp(coordinator: harness.coordinator));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Mic / AI'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('assistant_sheet')), findsOneWidget);

      // Preview then Cancel -> nothing persisted.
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

      // Editing prompt text after Preview invalidates stale Confirmation Card until re-previewed.
      await tester.enterText(
        find.byKey(const Key('assistant_prompt_field')),
        'pay tarumt fees in 20m',
      );
      await tester.tap(find.byKey(const Key('assistant_parse_button')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('assistant_confirmation_card')),
        findsOneWidget,
      );

      await tester.enterText(
        find.byKey(const Key('assistant_prompt_field')),
        'pay TAR UMT fees in 20m',
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('assistant_confirmation_card')),
        findsNothing,
      );

      await tester.tap(find.byKey(const Key('assistant_parse_button')));
      await tester.pumpAndSettle();
      expect(find.text('Pay TAR UMT fees'), findsOneWidget);

      // Enable Alarm sticky default, then toggle Alarm on Confirmation Card -> syncs Sticky=true before Confirm.
      await harness.coordinator.updatePreferences(
        const AppPreferences(defaultStickyForAlarm: true),
      );
      await tester.tap(find.byKey(const Key('confirmation_mode_alarm')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('confirmation_confirm_button')));
      await tester.pumpAndSettle();

      expect(harness.coordinator.scheduledReminders.length, 1);
      final saved = harness.coordinator.scheduledReminders.single;
      expect(saved.title, 'Pay TAR UMT fees');
      expect(saved.kind, ReminderKind.countdown);
      expect(saved.alertMode, AlertMode.alarm);
      expect(saved.sticky, isTrue);
      expect(saved.scheduledAt, DateTime(2026, 11, 30, 10, 20));
      expect(harness.bridge.scheduledTriggers.length, 1);

      // Edit in Sheet opens pre-filled QuickCreateSheet without saving duplicates.
      await tester.tap(find.text('Mic / AI'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('assistant_prompt_field')),
        'stretch every 2h',
      );
      await tester.tap(find.byKey(const Key('assistant_parse_button')));
      await tester.pumpAndSettle();

      // Test explicit Sticky toggle stays sticky when toggled back to Normal.
      await tester.tap(find.byKey(const Key('confirmation_sticky_toggle')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('confirmation_edit_sheet_button')));
      await tester.pumpAndSettle();

      expect(find.text('NEW REMINDER'), findsOneWidget);
      expect(find.text('Stretch'), findsOneWidget);
      expect(harness.coordinator.recurringSchedules, isEmpty);

      final saveBtn = find.byKey(const Key('quick_create_save_button'));
      await tester.ensureVisible(saveBtn);
      await tester.tap(saveBtn);
      await tester.pumpAndSettle();

      expect(harness.coordinator.scheduledReminders.length, 1);
      expect(harness.coordinator.recurringSchedules.length, 1);
      final rec = harness.coordinator.recurringSchedules.single;
      expect(rec.title, 'Stretch');
      expect(rec.sticky, isTrue);
      expect(rec.scheduleRule!.intervalValue, 2);
      expect(rec.scheduleRule!.intervalUnit, IntervalUnit.hours);
    },
  );
}
