import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:toodoo/src/app.dart';
import 'package:toodoo/src/application/reminder_coordinator.dart';
import 'package:toodoo/src/data/app_database.dart';
import 'package:toodoo/src/data/reminder_repository.dart';
import 'package:toodoo/src/domain/platform_contracts.dart';
import 'package:toodoo/src/domain/reminder.dart';
import 'package:toodoo/src/platform/method_channel_platform_bridge.dart';
import 'package:toodoo/src/platform/method_channel_secure_storage.dart';
import 'package:toodoo/src/ui/health_check_banner.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('MethodChannelPlatformBridge serializes all bridge calls, buffers early taps, and handles Health Check updates', () async {
    final recordedCalls = <MethodCall>[];
    const channel = MethodChannel('com.chamherman.toodoo/platform');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          recordedCalls.add(call);
          if (call.method == 'getHealthCheckStatus') {
            return <String, Object?>{
              'notificationsGranted': false,
              'exactAlarmsAllowed': false,
              'batteryOptimizationExempt': false,
              'oemManufacturer': 'xiaomi',
              'oemGuidance': 'Xiaomi MIUI/HyperOS: Enable Autostart and set Battery saver to No restrictions in App info.',
            };
          }
          if (call.method == 'consumeLaunchReminderId') {
            return 'rem-cold-tap';
          }
          if (call.method == 'isEndpointUrlAllowed') {
            final url = (call.arguments as Map)['url'] as String;
            return url.startsWith('https://');
          }
          return null;
        });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    final bridge = MethodChannelPlatformBridge(channel: channel);

    // Early tap arriving before setNotificationTapHandler attaches gets buffered.
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          channel.name,
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('onNotificationTapped', {
              'reminderId': 'rem-buffered',
            }),
          ),
          (_) {},
        );

    final receivedTaps = <String>[];
    var healthCallbacks = 0;
    var dbSyncCallbacks = 0;
    bridge.setNotificationTapHandler((id) async {
      receivedTaps.add(id);
    });
    bridge.setHealthCheckChangedHandler(() async {
      healthCallbacks += 1;
    });
    bridge.setDatabaseChangedHandler(() async {
      dbSyncCallbacks += 1;
    });
    expect(receivedTaps, ['rem-buffered']);

    await bridge.scheduleTrigger(
      PlatformTriggerRequest(
        reminderId: 'rem-1',
        title: 'Pay TARUMT fees',
        triggerAt: DateTime.utc(2026, 11, 30, 7, 0),
        alertMode: AlertMode.alarm,
        sticky: true,
        chimeId: 'phosphor_bell',
        vibrationOnly: true,
        maskOnLockScreen: true,
      ),
    );
    await bridge.cancelTrigger('rem-1');
    const payload = DueNotificationPayload(
      reminderId: 'rem-1',
      title: 'Pay TARUMT fees',
      alertMode: AlertMode.normal,
      sticky: false,
      maskOnLockScreen: true,
      chimeId: 'phosphor_bell',
      vibrationOnly: true,
    );
    await bridge.showNormalNotification(payload);
    await bridge.showStickyNotification(payload);
    await bridge.sendFollowUpNag(payload);
    await bridge.cancelNotification('rem-1');
    await bridge.startAlarmAlert(payload);
    await bridge.stopAlarmAlert('rem-1');
    final health = await bridge.getHealthCheckStatus();
    await bridge.openHealthCheckSetting(HealthCheckIssue.exactAlarmsDenied);
    final launchId = await bridge.consumeLaunchReminderId();
    final httpsAllowed = await bridge.isEndpointUrlAllowed(
      'https://api.openai.com/v1',
    );
    final publicHttpAllowed = await bridge.isEndpointUrlAllowed(
      'http://api.openai.com/v1',
    );

    expect(recordedCalls.map((c) => c.method), [
      'scheduleTrigger',
      'cancelTrigger',
      'showNormalNotification',
      'showStickyNotification',
      'sendFollowUpNag',
      'cancelNotification',
      'startAlarmAlert',
      'stopAlarmAlert',
      'getHealthCheckStatus',
      'openHealthCheckSetting',
      'consumeLaunchReminderId',
      'isEndpointUrlAllowed',
      'isEndpointUrlAllowed',
    ]);
    expect(httpsAllowed, isTrue);
    expect(publicHttpAllowed, isFalse);
    final scheduleArgs = Map<String, Object?>.from(
      recordedCalls[0].arguments! as Map,
    );
    expect(scheduleArgs['reminderId'], 'rem-1');
    expect(scheduleArgs['title'], 'Pay TARUMT fees');
    expect(scheduleArgs['maskOnLockScreen'], isTrue);
    expect(scheduleArgs['chimeId'], 'phosphor_bell');
    expect(scheduleArgs['vibrationOnly'], isTrue);

    final notifArgs = Map<String, Object?>.from(
      recordedCalls[2].arguments! as Map,
    );
    expect(notifArgs['maskOnLockScreen'], isTrue);
    expect(notifArgs['lockScreenTitle'], '1 Reminder Due');

    expect(health.notificationsGranted, isFalse);
    expect(health.exactAlarmsAllowed, isFalse);
    expect(health.batteryOptimizationExempt, isFalse);
    expect(health.oemManufacturer, 'xiaomi');
    expect(health.oemGuidance, contains('Autostart'));
    expect(launchId, 'rem-cold-tap');

    // Warm tap & Health Check update messages route directly when bound.
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          channel.name,
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('onNotificationTapped', {
              'reminderId': 'rem-live',
            }),
          ),
          (_) {},
        );
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          channel.name,
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('onHealthCheckChanged', null),
          ),
          (_) {},
        );
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          channel.name,
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('onDatabaseUpdated', null),
          ),
          (_) {},
        );
    expect(receivedTaps, ['rem-buffered', 'rem-live']);
    expect(healthCallbacks, 1);
    expect(dbSyncCallbacks, 1);
  });

  testWidgets(
    'cold-start launch tap, Settings unwind tap, alarm queue focus, and resolved-target filtering work cleanly',
    (tester) async {
      sqfliteFfiInit();
      final db = await AppDatabase.openForTesting(databaseFactoryFfiNoIsolate);
      final repository = SqliteReminderRepository(db);
      var now = DateTime(2026, 11, 29, 10, 0);
      final clock = _MutableClock(() => now);

      Future<void> Function(String reminderId)? tapHandler;
      String? coldLaunchId;
      var shownNotifications = 0;

      // Seed a reminder first, then initialize a fresh coordinator simulating cold launch from tap.
      final seedBridge = _TapBridge(
        onSetTapHandler: (_) {},
        consumeLaunch: () async => null,
      );
      final seedCoordinator = ReminderCoordinator(
        repository: repository,
        clock: clock,
        platformBridge: seedBridge,
      );
      await seedCoordinator.initialize();
      final coldTarget = await seedCoordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'Cold launch target',
          triggerAt: DateTime(2026, 11, 29, 10, 30),
        ),
      );
      seedCoordinator.dispose();

      coldLaunchId = coldTarget.id;
      final coordinator = ReminderCoordinator(
        repository: repository,
        clock: clock,
        platformBridge: _TapBridge(
          onSetTapHandler: (h) => tapHandler = h,
          consumeLaunch: () async {
            final v = coldLaunchId;
            coldLaunchId = null;
            return v;
          },
          onNotificationShown: () => shownNotifications += 1,
        ),
      );
      addTearDown(() async {
        coordinator.dispose();
        await db.close();
      });

      await coordinator.initialize();
      await tester.pumpWidget(TooDooApp(coordinator: coordinator));
      await tester.pumpAndSettle();

      // Cold launch tap opens editor straight away.
      expect(find.text('EDIT REMINDER'), findsOneWidget);
      Navigator.of(tester.element(find.text('EDIT REMINDER'))).pop();
      await tester.pumpAndSettle();

      // Navigate into SettingsScreen, fire Scheduled solo reminder at trigger time, and simulate tap.
      await tester.tap(find.byKey(const Key('thumb_settings_button')));
      await tester.pumpAndSettle();
      expect(find.text('SETTINGS'), findsOneWidget);

      now = DateTime(2026, 11, 29, 10, 30);
      shownNotifications = 0;
      await tapHandler!(coldTarget.id);
      await tester.pumpAndSettle();

      // Settings route unwound, editor opened directly, and tapped notification did not duplicate-post.
      expect(find.text('SETTINGS'), findsNothing);
      expect(find.text('EDIT REMINDER'), findsOneWidget);
      expect(shownNotifications, 0);
      Navigator.of(tester.element(find.text('EDIT REMINDER'))).pop();
      await tester.pumpAndSettle();

      // Completed reminder tap does not open editor.
      await coordinator.completeReminder(coldTarget.id);
      await tapHandler!(coldTarget.id);
      await tester.pumpAndSettle();
      expect(find.text('EDIT REMINDER'), findsNothing);

      // Two same-minute Alarm Reminders into ringing queue keep combined Alarm Queue Card visible on tap.
      final alarm1 = await coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'Morning alarm A',
          triggerAt: DateTime(2026, 11, 29, 10, 35),
          alertMode: AlertMode.alarm,
          sticky: true,
        ),
      );
      await coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'Morning alarm B',
          triggerAt: DateTime(2026, 11, 29, 10, 35),
          alertMode: AlertMode.alarm,
          sticky: true,
        ),
      );
      now = DateTime(2026, 11, 29, 10, 35);
      await coordinator.fireDueReminders();
      await tester.pumpAndSettle();

      await tapHandler!(alarm1.id);
      await tester.pumpAndSettle();
      expect(find.text('EDIT REMINDER'), findsNothing);
      expect(find.byKey(const Key('unified_alarm_queue_card')), findsOneWidget);

      // Simulate native background SQLite transition (Scheduled -> Due) -> runPeriodicMaintenance syncs timeline cleanly.
      final futureBg = await coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'Native background transition',
          triggerAt: DateTime(2026, 11, 29, 10, 45),
        ),
      );
      await db.update(
        'reminders',
        {
          'state': ReminderState.due.storageKey,
          'missed_count': 1,
          'updated_at': DateTime(2026, 11, 29, 10, 45).millisecondsSinceEpoch,
        },
        where: 'id = ?',
        whereArgs: [futureBg.id],
      );
      var maintenanceNotifications = 0;
      void countListener() => maintenanceNotifications += 1;
      coordinator.addListener(countListener);
      await coordinator.runPeriodicMaintenance();
      expect(coordinator.dueReminders.any((r) => r.id == futureBg.id), isTrue);
      expect(maintenanceNotifications, 1);

      // No-op maintenance tick when nothing changed does not spam listeners.
      await coordinator.runPeriodicMaintenance();
      expect(maintenanceNotifications, 1);
      coordinator.removeListener(countListener);
    },
  );

  test('onDatabaseUpdated reloads SQLite changes from native shade actions and dispose detaches handler', () async {
    sqfliteFfiInit();
    final db = await AppDatabase.openForTesting(databaseFactoryFfi);
    addTearDown(db.close);

    const channel = MethodChannel('com.chamherman.toodoo/platform');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async => null);
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    final repository = SqliteReminderRepository(db);
    final bridge = MethodChannelPlatformBridge(channel: channel);
    var now = DateTime(2026, 11, 29, 14, 0);
    final coordinator = ReminderCoordinator(
      repository: repository,
      clock: _MutableClock(() => now),
      platformBridge: bridge,
    );
    await coordinator.initialize();

    final created = await coordinator.createOneShotReminder(
      OneShotReminderInput(
        title: 'Shade Complete Sync Check',
        triggerAt: now.add(const Duration(minutes: 5)),
        alertMode: AlertMode.alarm,
        sticky: true,
      ),
    );
    now = now.add(const Duration(minutes: 5));
    await coordinator.fireDueReminders();
    expect(coordinator.dueReminders.map((r) => r.id), [created.id]);

    var notifications = 0;
    coordinator.addListener(() => notifications += 1);

    // Simulate native BroadcastReceiver completing the reminder directly in SQLite.
    await db.update(
      'reminders',
      {
        'state': ReminderState.completed.storageKey,
        'alarm_ringing': 0,
        'missed_count': 0,
        'updated_at': now.millisecondsSinceEpoch + 1000,
      },
      where: 'id = ?',
      whereArgs: [created.id],
    );

    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          channel.name,
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('onDatabaseUpdated', null),
          ),
          (_) {},
        );
    await pumpEventQueue();

    expect(coordinator.dueReminders, isEmpty);
    expect(notifications, 1);

    coordinator.dispose();
    // Subsequent native sync message after dispose must not throw or notify.
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          channel.name,
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('onDatabaseUpdated', null),
          ),
          (_) {},
        );
    expect(notifications, 1);
  });

  testWidgets(
    'HealthCheckBanner displays OEM guidance when restricted and stays hidden when healthy',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HealthCheckBanner(
              status: const HealthCheckStatus(
                batteryOptimizationExempt: false,
                oemManufacturer: 'samsung',
                oemGuidance: 'Samsung One UI: Open Battery settings and set TooDoo to Unrestricted.',
              ),
              onOpenIssue: (_) {},
            ),
          ),
        ),
      );
      expect(find.byKey(const Key('health_check_banner')), findsOneWidget);
      expect(
        find.byKey(const Key('health_check_oem_guidance')),
        findsOneWidget,
      );
      expect(find.textContaining('Samsung One UI'), findsOneWidget);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HealthCheckBanner(
              status: const HealthCheckStatus(
                notificationsGranted: true,
                exactAlarmsAllowed: true,
                batteryOptimizationExempt: true,
                oemManufacturer: 'samsung',
                oemGuidance: 'Samsung One UI: Open Battery settings and set TooDoo to Unrestricted.',
              ),
              onOpenIssue: (_) {},
            ),
          ),
        ),
      );
      expect(find.byKey(const Key('health_check_banner')), findsNothing);
      expect(find.byKey(const Key('health_check_oem_guidance')), findsNothing);
    },
  );

  test('MethodChannelSecureStorage serializes write/read/delete/deleteAll over secure_storage channel', () async {
    final calls = <MethodCall>[];
    final backing = <String, String>{};
    const secureChannel = MethodChannel('com.chamherman.toodoo/secure_storage');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureChannel, (call) async {
          calls.add(call);
          final args = Map<String, Object?>.from(
            (call.arguments as Map?) ?? const <String, Object?>{},
          );
          switch (call.method) {
            case 'writeSecret':
              backing[args['key']! as String] = args['value']! as String;
              return null;
            case 'readSecret':
              return backing[args['key']! as String];
            case 'deleteSecret':
              backing.remove(args['key']! as String);
              return null;
            case 'deleteAllSecrets':
              backing.clear();
              return null;
            default:
              return null;
          }
        });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(secureChannel, null);
    });

    final storage = MethodChannelSecureStorage(channel: secureChannel);
    await storage.writeSecret('byok_api_key', 'sk-test-keystore');
    expect(await storage.readSecret('byok_api_key'), 'sk-test-keystore');

    await storage.writeSecret('second_key', 'tok-2');
    await storage.deleteSecret('byok_api_key');
    expect(await storage.readSecret('byok_api_key'), isNull);
    expect(await storage.readSecret('second_key'), 'tok-2');

    await storage.deleteAllSecrets();
    expect(await storage.readSecret('second_key'), isNull);
    expect(calls.map((c) => c.method).toList(), [
      'writeSecret',
      'readSecret',
      'writeSecret',
      'deleteSecret',
      'readSecret',
      'readSecret',
      'deleteAllSecrets',
      'readSecret',
    ]);
  });
}

class _MutableClock implements Clock {
  const _MutableClock(this._readNow);

  final DateTime Function() _readNow;

  @override
  DateTime now() => _readNow();

  @override
  String get timeZoneId => 'Asia/Kuala_Lumpur';

  @override
  Duration get utcOffset => const Duration(hours: 8);

  @override
  DateTime toWallClock(DateTime value) => value.toLocal();
}

class _TapBridge extends NoopPlatformBridge {
  const _TapBridge({
    required this.onSetTapHandler,
    required this.consumeLaunch,
    this.onNotificationShown,
  });

  final void Function(Future<void> Function(String reminderId)? handler)
  onSetTapHandler;
  final Future<String?> Function() consumeLaunch;
  final VoidCallback? onNotificationShown;

  @override
  Future<void> showNormalNotification(DueNotificationPayload payload) async {
    onNotificationShown?.call();
  }

  @override
  Future<String?> consumeLaunchReminderId() => consumeLaunch();

  @override
  void setNotificationTapHandler(
    Future<void> Function(String reminderId)? handler,
  ) {
    onSetTapHandler(handler);
  }
}
