import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:toodoo/src/app.dart';
import 'package:toodoo/src/application/backup_service.dart';
import 'package:toodoo/src/application/reminder_coordinator.dart';
import 'package:toodoo/src/data/app_database.dart';
import 'package:toodoo/src/data/reminder_repository.dart';
import 'package:toodoo/src/domain/app_preferences.dart';
import 'package:toodoo/src/domain/platform_contracts.dart';
import 'package:toodoo/src/domain/quiet_hours.dart';
import 'package:toodoo/src/domain/reminder.dart';
import 'package:toodoo/src/domain/schedule_rule.dart';
import 'package:toodoo/src/ui/toodoo_theme.dart';

import 'seam1_one_shot_reminder_test.dart';

class _SettingsHarness {
  _SettingsHarness._({
    required this.db,
    required this.repository,
    required this.clock,
    required this.bridge,
    required this.secureStorage,
    required this.coordinator,
  });

  final Database db;
  final SqliteReminderRepository repository;
  final FakeClock clock;
  final RecordingPlatformBridge bridge;
  final MemorySecureStorage secureStorage;
  final ReminderCoordinator coordinator;

  static Future<_SettingsHarness> create({
    bool widgetTest = false,
    DateTime? initialNow,
    HealthCheckStatus healthStatus = const HealthCheckStatus.healthy(),
  }) async {
    sqfliteFfiInit();
    final factory = widgetTest
        ? databaseFactoryFfiNoIsolate
        : databaseFactoryFfi;
    final db = await AppDatabase.openForTesting(factory);
    final repository = SqliteReminderRepository(db);
    final clock = FakeClock(initialNow ?? DateTime(2026, 11, 29, 9, 0));
    final bridge = RecordingPlatformBridge()..healthCheckStatus = healthStatus;
    final secureStorage = MemorySecureStorage();
    final coordinator = ReminderCoordinator(
      repository: repository,
      clock: clock,
      platformBridge: bridge,
    );
    await coordinator.initialize();
    return _SettingsHarness._(
      db: db,
      repository: repository,
      clock: clock,
      bridge: bridge,
      secureStorage: secureStorage,
      coordinator: coordinator,
    );
  }

  Future<void> dispose() async {
    coordinator.dispose();
    await db.close();
  }
}

void main() {
  test('preferences persist in SQLite, apply defaults, and propagate audio/privacy to PlatformBridge', () async {
    final harness = await _SettingsHarness.create();
    addTearDown(harness.dispose);

    expect(harness.coordinator.preferences.palette, RetroPalette.mutedAmber);
    expect(harness.coordinator.preferences.defaultAlertMode, AlertMode.normal);
    expect(harness.coordinator.preferences.maskLockScreen, isFalse);

    await harness.coordinator.updatePreferences(
      const AppPreferences(
        palette: RetroPalette.sagePhosphor,
        defaultAlertMode: AlertMode.alarm,
        defaultStickyForNormal: true,
        defaultStickyForAlarm: true,
        defaultFollowUpNagMaxCount: 4,
        selectedChime: BuiltInChime.phosphorBell,
        vibrationOnly: true,
        maskLockScreen: true,
      ),
    );

    // Verify SQLite reload preserves all settings.
    final reloaded = ReminderCoordinator(
      repository: harness.repository,
      clock: harness.clock,
      platformBridge: harness.bridge,
    );
    await reloaded.initialize();
    addTearDown(reloaded.dispose);

    expect(reloaded.preferences.palette, RetroPalette.sagePhosphor);
    expect(reloaded.preferences.defaultAlertMode, AlertMode.alarm);
    expect(reloaded.preferences.defaultStickyForNormal, isTrue);
    expect(reloaded.preferences.defaultStickyForAlarm, isTrue);
    expect(reloaded.preferences.defaultFollowUpNagMaxCount, 4);
    expect(reloaded.preferences.selectedChime, BuiltInChime.phosphorBell);
    expect(reloaded.preferences.vibrationOnly, isTrue);
    expect(reloaded.preferences.maskLockScreen, isTrue);

    // Creating without explicit alertMode/sticky/maxCount inherits defaults.
    final reminder = await reloaded.createOneShotReminder(
      OneShotReminderInput(
        title: 'Take meds privately',
        triggerAt: DateTime(2026, 11, 29, 9, 30),
        followUpNag: const FollowUpNagConfig(intervalMinutes: 5),
      ),
    );
    expect(reminder.alertMode, AlertMode.alarm);
    expect(reminder.sticky, isTrue);
    expect(reminder.followUpNag?.maxCount, 4);

    expect(harness.bridge.scheduledTriggers.last.chimeId, 'phosphor_bell');
    expect(harness.bridge.scheduledTriggers.last.vibrationOnly, isTrue);

    harness.clock.setNow(DateTime(2026, 11, 29, 9, 30));
    await reloaded.fireDueReminders();

    final stickyPayload = harness.bridge.shownStickyNotifications.last;
    expect(stickyPayload.title, 'Take meds privately');
    expect(stickyPayload.maskOnLockScreen, isTrue);
    expect(stickyPayload.lockScreenTitle, '1 Reminder Due');
    expect(stickyPayload.chimeId, 'phosphor_bell');
    expect(stickyPayload.vibrationOnly, isTrue);

    // Toggling lock-screen privacy updates already-Due Sticky notifications cleanly.
    await reloaded.updatePreferences(
      reloaded.preferences.copyWith(maskLockScreen: false),
    );
    expect(
      harness.bridge.shownStickyNotifications.last.maskOnLockScreen,
      isFalse,
    );
    expect(
      harness.bridge.shownStickyNotifications.last.lockScreenTitle,
      'Take meds privately',
    );
  });

  test('versioned JSON export omits BYOK SecureStorage secrets, rejects invalid imports, and restores cleanly', () async {
    final source = await _SettingsHarness.create();
    addTearDown(source.dispose);

    const secretKeyValue = 'sk-byok-super-secret-do-not-export-9988';
    await source.secureStorage.writeSecret('byok_api_key', secretKeyValue);
    await source.secureStorage.writeSecret('custom_endpoint_token', 'tok-xyz');

    await source.coordinator.updatePreferences(
      const AppPreferences(
        palette: RetroPalette.slateIce,
        defaultAlertMode: AlertMode.alarm,
        defaultStickyForAlarm: true,
        defaultFollowUpNagMaxCount: 6,
        selectedChime: BuiltInChime.retroRadar,
        vibrationOnly: false,
        maskLockScreen: true,
      ),
    );
    await source.coordinator.updateQuietHours(
      const QuietHoursConfig(
        enabled: true,
        startMinutes: 22 * 60,
        endMinutes: 6 * 60,
        alarmBehavior: QuietAlarmBehavior.ringNormally,
        normalAndNagBehavior: QuietNormalAndNagBehavior.deferToEnd,
      ),
    );

    final futureOneShot = await source.coordinator.createOneShotReminder(
      OneShotReminderInput(
        title: 'Flight check-in',
        notes: 'Gate B2',
        triggerAt: DateTime(2026, 11, 29, 14, 0),
        alertMode: AlertMode.normal,
        sticky: false,
      ),
    );
    final recurring = await source.coordinator.createRecurringSchedule(
      RecurringScheduleInput(
        title: 'Stretch neck',
        firstTriggerAt: DateTime(2026, 11, 29, 9, 15),
        rule: const ScheduleRule(
          intervalValue: 30,
          intervalUnit: IntervalUnit.minutes,
        ),
      ),
    );
    source.clock.setNow(DateTime(2026, 11, 29, 9, 15));
    await source.coordinator.fireDueReminders();
    await source.coordinator.completeReminder(recurring.id);

    final toArchive = await source.coordinator.createOneShotReminder(
      OneShotReminderInput(
        title: 'Archived errand',
        triggerAt: DateTime(2026, 11, 29, 18, 0),
      ),
    );
    await source.coordinator.archiveReminder(toArchive.id);

    // Add a currently Due Alarm+Sticky item so backup restoration also proves
    // active Due Sticky/Alarm re-presentation on import.
    final dueAlarm = await source.coordinator.createOneShotReminder(
      OneShotReminderInput(
        title: 'Due alarm backup',
        triggerAt: DateTime(2026, 11, 29, 9, 16),
        alertMode: AlertMode.alarm,
        sticky: true,
      ),
    );
    source.clock.setNow(DateTime(2026, 11, 29, 9, 16));
    await source.coordinator.fireDueReminders();

    final jsonString = await source.coordinator.exportBackupJson();
    expect(jsonString.contains(secretKeyValue), isFalse);
    expect(jsonString.contains('byok_api_key'), isFalse);
    expect(jsonString.contains('tok-xyz'), isFalse);

    final decoded = jsonDecode(jsonString) as Map<String, dynamic>;
    expect(decoded['schemaVersion'], BackupService.currentSchemaVersion);
    expect((decoded['reminders'] as List).length, 4);
    expect((decoded['scheduleRules'] as List).length, 1);
    expect((decoded['occurrences'] as List).length, 1);
    expect((decoded['quietHours'] as Map)['enabled'], isTrue);
    expect((decoded['preferences'] as Map)['palette'], 'slate_ice');

    // Import into a target DB containing an existing reminder and verify bad
    // imports reject cleanly without corrupting SQLite.
    final target = await _SettingsHarness.create(
      initialNow: DateTime(2026, 11, 29, 9, 20),
    );
    addTearDown(target.dispose);
    await target.coordinator.createOneShotReminder(
      OneShotReminderInput(
        title: 'Must survive failed import',
        triggerAt: DateTime(2026, 11, 29, 12, 0),
      ),
    );

    final validReminders = decoded['reminders'] as List;
    for (final badPayload in [
      '{not json',
      jsonEncode({'reminders': []}),
      jsonEncode({...decoded, 'schemaVersion': 99}),
      jsonEncode({
        ...decoded,
        'reminders': [
          {'id': 'broken'},
        ],
      }),
      jsonEncode({
        ...decoded,
        'reminders': [
          {...(validReminders.first as Map), 'title': '   '},
        ],
        'scheduleRules': [],
        'occurrences': [],
      }),
      jsonEncode({
        ...decoded,
        'scheduleRules': [
          {
            'reminder_id': futureOneShot.id,
            'interval_value': 15,
            'interval_unit': 'minutes',
            'anchor_mode': 'fixed_clock',
            'issued_occurrences': 0,
          },
        ],
      }),
      jsonEncode({
        ...decoded,
        'scheduleRules': [
          {
            ...(decoded['scheduleRules'] as List).first as Map,
            'active_hours_start': -10,
            'active_hours_end': 600,
          },
        ],
      }),
    ]) {
      await expectLater(
        () => target.coordinator.importBackupJson(badPayload),
        throwsA(isA<BackupValidationException>()),
      );
      expect(
        target.coordinator.scheduledReminders.single.title,
        'Must survive failed import',
      );
    }

    // Now import valid backup and verify full state + trigger recalculation
    // + re-presentation of Due alerts (with zero stale triggers on Due items).
    target.bridge.scheduledTriggers.clear();
    target.bridge.shownStickyNotifications.clear();
    target.bridge.startedAlarmIds.clear();
    await target.coordinator.importBackupJson(jsonString);

    expect(target.coordinator.preferences.palette, RetroPalette.slateIce);
    expect(
      target.coordinator.preferences.selectedChime,
      BuiltInChime.retroRadar,
    );
    expect(target.coordinator.quietHours.enabled, isTrue);
    expect(target.coordinator.quietHours.startMinutes, 22 * 60);
    expect(
      target.coordinator.scheduledReminders.any(
        (r) => r.id == futureOneShot.id && r.title == 'Flight check-in',
      ),
      isTrue,
    );
    expect(target.coordinator.recurringSchedules.single.id, recurring.id);
    expect(
      target.bridge.shownStickyNotifications.any(
        (n) => n.reminderId == dueAlarm.id,
      ),
      isTrue,
    );
    expect(target.bridge.startedAlarmIds, contains(dueAlarm.id));

    final history = await target.coordinator.loadHistory();
    expect(
      history.archivedOrCompletedReminders.any((r) => r.id == toArchive.id),
      isTrue,
    );
    expect(history.completedOccurrences.length, 1);

    // Scheduled items recalculated triggers on PlatformBridge; finished Due one-shot did not.
    final scheduledIds = target.bridge.scheduledTriggers
        .map((t) => t.reminderId)
        .toSet();
    expect(scheduledIds, containsAll([futureOneShot.id, recurring.id]));
    expect(scheduledIds, isNot(contains(dueAlarm.id)));
  });

  testWidgets(
    'Settings switches retro palettes while keeping charcoal surfaces, configures defaults, toggles Health Check banner, and handles backup UI',
    (tester) async {
      final harness = await _SettingsHarness.create(
        widgetTest: true,
        healthStatus: const HealthCheckStatus(
          notificationsGranted: false,
          exactAlarmsAllowed: false,
          batteryOptimizationExempt: true,
        ),
      );
      addTearDown(harness.dispose);

      await tester.pumpWidget(TooDooApp(coordinator: harness.coordinator));
      await tester.pumpAndSettle();

      // Health Check banner shows on HomeScreen only when unhealthy.
      expect(find.byKey(const Key('health_check_banner')), findsOneWidget);
      await tester.tap(
        find.byKey(const Key('health_action_exactAlarmsDenied')),
      );
      await tester.pumpAndSettle();
      expect(harness.bridge.openedHealthCheckSettings, [
        HealthCheckIssue.exactAlarmsDenied,
      ]);

      // Open Settings from bottom thumb bar.
      await tester.tap(find.byKey(const Key('thumb_settings_button')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('health_check_banner')), findsOneWidget);

      // Switch to Sage Phosphor, then Slate Ice and check MaterialApp theme.
      await tester.tap(find.byKey(const Key('palette_sage_phosphor')));
      await tester.pumpAndSettle();
      var app = tester.widget<MaterialApp>(find.byType(MaterialApp));
      expect(app.theme?.colorScheme.primary, TooDooColors.sageAccent);
      expect(app.theme?.scaffoldBackgroundColor, const Color(0xFF131417));
      expect(app.theme?.cardColor, const Color(0xFF1C1E23));
      expect(app.theme?.textTheme.bodyMedium?.color, const Color(0xFFCFD3DA));
      expect(app.theme?.textTheme.bodySmall?.color, const Color(0xFF7E8591));

      await tester.tap(find.byKey(const Key('palette_slate_ice')));
      await tester.pumpAndSettle();
      app = tester.widget<MaterialApp>(find.byType(MaterialApp));
      expect(app.theme?.colorScheme.primary, TooDooColors.slateAccent);

      // Configure default AlertMode/Sticky/Nag/Chime/Vibration/Privacy.
      await tester.ensureVisible(find.byKey(const Key('default_alert_alarm')));
      await tester.tap(find.byKey(const Key('default_alert_alarm')));
      await tester.ensureVisible(
        find.byKey(const Key('default_sticky_alarm_switch')),
      );
      await tester.tap(find.byKey(const Key('default_sticky_alarm_switch')));
      await tester.ensureVisible(
        find.byKey(const Key('default_nag_max_field')),
      );
      await tester.enterText(
        find.byKey(const Key('default_nag_max_field')),
        '3',
      );
      await tester.ensureVisible(find.byKey(const Key('chime_phosphor_bell')));
      await tester.tap(find.byKey(const Key('chime_phosphor_bell')));
      await tester.ensureVisible(
        find.byKey(const Key('vibration_only_switch')),
      );
      await tester.tap(find.byKey(const Key('vibration_only_switch')));
      await tester.ensureVisible(
        find.byKey(const Key('lock_screen_mask_switch')),
      );
      await tester.tap(find.byKey(const Key('lock_screen_mask_switch')));
      await tester.pumpAndSettle();

      expect(harness.coordinator.preferences.defaultAlertMode, AlertMode.alarm);
      expect(harness.coordinator.preferences.defaultStickyForAlarm, isTrue);
      expect(harness.coordinator.preferences.defaultFollowUpNagMaxCount, 3);
      expect(
        harness.coordinator.preferences.selectedChime,
        BuiltInChime.phosphorBell,
      );
      expect(harness.coordinator.preferences.vibrationOnly, isTrue);
      expect(harness.coordinator.preferences.maskLockScreen, isTrue);

      // Export JSON, test invalid JSON error feedback, then restore valid JSON via UI.
      await tester.ensureVisible(find.byKey(const Key('export_json_button')));
      await tester.tap(find.byKey(const Key('export_json_button')));
      await tester.pumpAndSettle();
      final exportedField = tester.widget<SelectableText>(
        find.byKey(const Key('backup_json_output')),
      );
      final validUiBackupJson = exportedField.data!;
      expect(validUiBackupJson, contains('"schemaVersion"'));
      expect(validUiBackupJson, contains('"slate_ice"'));

      await tester.ensureVisible(find.byKey(const Key('import_json_button')));
      await tester.tap(find.byKey(const Key('import_json_button')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('import_json_field')),
        '{"schemaVersion":99}',
      );
      await tester.tap(find.byKey(const Key('import_json_confirm_button')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('import_error_text')), findsOneWidget);

      // Replace invalid payload with exported backup using Slate/Muted defaults
      // modified first so UI valid import visibly restores and clears export preview.
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('palette_muted_amber')));
      await tester.tap(find.byKey(const Key('palette_muted_amber')));
      await tester.pumpAndSettle();
      expect(harness.coordinator.preferences.palette, RetroPalette.mutedAmber);

      await tester.ensureVisible(find.byKey(const Key('import_json_button')));
      await tester.tap(find.byKey(const Key('import_json_button')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('import_json_field')),
        validUiBackupJson,
      );
      await tester.tap(find.byKey(const Key('import_json_confirm_button')));
      await tester.pumpAndSettle();
      expect(harness.coordinator.preferences.palette, RetroPalette.slateIce);
      expect(find.byKey(const Key('backup_json_output')), findsNothing);

      // Fix health status -> banner disappears from Settings AND Home.
      harness.bridge.healthCheckStatus = const HealthCheckStatus.healthy();
      await harness.coordinator.refreshHealthCheck();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('health_check_banner')), findsNothing);

      // Return Home, verify banner hidden, open QuickCreate and check defaults.
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('health_check_banner')), findsNothing);

      await tester.tap(find.byKey(const Key('thumb_add_button')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('quick_create_title_field')),
        'Default-configured alarm',
      );
      await tester.ensureVisible(find.byKey(const Key('follow_up_nag_toggle')));
      await tester.tap(find.byKey(const Key('follow_up_nag_toggle')));
      await tester.pumpAndSettle();
      final nagMaxField = tester.widget<TextField>(
        find.byKey(const Key('follow_up_nag_max_field')),
      );
      expect(nagMaxField.controller?.text, '3');

      await tester.tap(find.byKey(const Key('quick_create_save_button')));
      await tester.pumpAndSettle();

      final saved = harness.coordinator.scheduledReminders.single;
      expect(saved.alertMode, AlertMode.alarm);
      expect(saved.sticky, isTrue);
      expect(saved.followUpNag?.maxCount, 3);
    },
  );
}
