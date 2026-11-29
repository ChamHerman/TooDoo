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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('MethodChannelPlatformBridge serializes triggers, lock-screen notifications, Health Check calls, and tap callbacks', () async {
    final recordedCalls = <MethodCall>[];
    const channel = MethodChannel('com.chamherman.toodoo/platform');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          recordedCalls.add(call);
          if (call.method == 'getHealthCheckStatus') {
            return <String, Object?>{
              'notificationsGranted': false,
              'exactAlarmsAllowed': false,
              'batteryOptimizationExempt': true,
            };
          }
          if (call.method == 'consumeLaunchReminderId') {
            return 'rem-cold-tap';
          }
          return null;
        });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    final bridge = MethodChannelPlatformBridge(channel: channel);
    String? tappedId;
    bridge.setNotificationTapHandler((id) async {
      tappedId = id;
    });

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
    await bridge.showNormalNotification(
      const DueNotificationPayload(
        reminderId: 'rem-1',
        title: 'Pay TARUMT fees',
        alertMode: AlertMode.normal,
        sticky: false,
        maskOnLockScreen: true,
        chimeId: 'phosphor_bell',
        vibrationOnly: true,
      ),
    );
    final health = await bridge.getHealthCheckStatus();
    await bridge.openHealthCheckSetting(HealthCheckIssue.exactAlarmsDenied);
    final launchId = await bridge.consumeLaunchReminderId();

    expect(recordedCalls.map((c) => c.method), [
      'scheduleTrigger',
      'showNormalNotification',
      'getHealthCheckStatus',
      'openHealthCheckSetting',
      'consumeLaunchReminderId',
    ]);
    final scheduleArgs = Map<String, Object?>.from(
      recordedCalls[0].arguments! as Map,
    );
    expect(scheduleArgs['reminderId'], 'rem-1');
    expect(scheduleArgs['title'], 'Pay TARUMT fees');
    expect(scheduleArgs['maskOnLockScreen'], isTrue);
    expect(scheduleArgs['chimeId'], 'phosphor_bell');
    expect(scheduleArgs['vibrationOnly'], isTrue);

    final notifArgs = Map<String, Object?>.from(
      recordedCalls[1].arguments! as Map,
    );
    expect(notifArgs['maskOnLockScreen'], isTrue);
    expect(notifArgs['lockScreenTitle'], '1 Reminder Due');

    expect(health.notificationsGranted, isFalse);
    expect(health.exactAlarmsAllowed, isFalse);
    expect(health.batteryOptimizationExempt, isTrue);
    expect(launchId, 'rem-cold-tap');

    // Simulate native Android -> Flutter tap invocation.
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
    expect(tappedId, 'rem-live');
  });

  testWidgets(
    'tapping a notification body opens the targeted Reminder editor or focuses the combined Alarm queue card',
    (tester) async {
      sqfliteFfiInit();
      final db = await AppDatabase.openForTesting(databaseFactoryFfiNoIsolate);
      final repository = SqliteReminderRepository(db);
      var now = DateTime(2026, 11, 29, 10, 0);
      final clock = _MutableClock(() => now);

      Future<void> Function(String reminderId)? tapHandler;
      String? pendingLaunchId;
      final coordinator = ReminderCoordinator(
        repository: repository,
        clock: clock,
        platformBridge: _TapBridge(
          onSetTapHandler: (h) => tapHandler = h,
          consumeLaunch: () async {
            final v = pendingLaunchId;
            pendingLaunchId = null;
            return v;
          },
        ),
      );
      addTearDown(() async {
        coordinator.dispose();
        await db.close();
      });

      await coordinator.initialize();
      final solo = await coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'Solo tap target',
          triggerAt: DateTime(2026, 11, 29, 11, 0),
        ),
      );

      await tester.pumpWidget(TooDooApp(coordinator: coordinator));
      await tester.pumpAndSettle();

      // Simulate notification tap for solo Reminder.
      await tapHandler!(solo.id);
      await tester.pumpAndSettle();
      expect(find.text('EDIT REMINDER'), findsOneWidget);
      final titleField = tester.widget<TextField>(
        find.byKey(const Key('quick_create_title_field')),
      );
      expect(titleField.controller?.text, 'Solo tap target');

      // Close editor and trigger two same-minute Alarm Reminders into ringing queue.
      Navigator.of(tester.element(find.text('EDIT REMINDER'))).pop();
      await tester.pumpAndSettle();

      final alarm1 = await coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'Morning alarm A',
          triggerAt: DateTime(2026, 11, 29, 10, 5),
          alertMode: AlertMode.alarm,
          sticky: true,
        ),
      );
      await coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'Morning alarm B',
          triggerAt: DateTime(2026, 11, 29, 10, 5),
          alertMode: AlertMode.alarm,
          sticky: true,
        ),
      );
      now = DateTime(2026, 11, 29, 10, 5);
      await coordinator.fireDueReminders();
      await tester.pumpAndSettle();

      // Tapping notification for queued Alarm keeps combined Alarm Queue Card visible instead of single editor.
      await tapHandler!(alarm1.id);
      await tester.pumpAndSettle();
      expect(find.text('EDIT REMINDER'), findsNothing);
      expect(find.byKey(const Key('unified_alarm_queue_card')), findsOneWidget);
    },
  );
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
  });

  final void Function(Future<void> Function(String reminderId)? handler)
  onSetTapHandler;
  final Future<String?> Function() consumeLaunch;

  @override
  Future<String?> consumeLaunchReminderId() => consumeLaunch();

  @override
  void setNotificationTapHandler(
    Future<void> Function(String reminderId)? handler,
  ) {
    onSetTapHandler(handler);
  }
}
