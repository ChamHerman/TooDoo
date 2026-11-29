import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:toodoo/src/application/reminder_coordinator.dart';
import 'package:toodoo/src/data/app_database.dart';
import 'package:toodoo/src/data/reminder_repository.dart';
import 'package:toodoo/src/domain/platform_contracts.dart';
import 'package:toodoo/src/domain/reminder.dart';

class FakeClock implements Clock {
  FakeClock(
    DateTime initialNow, {
    String timeZoneId = 'Asia/Kuala_Lumpur',
    Duration utcOffset = const Duration(hours: 8),
  }) : this._withOffset(initialNow, timeZoneId, utcOffset);

  FakeClock._withOffset(this._now, this.timeZoneId, this._utcOffset);

  DateTime _now;

  @override
  String timeZoneId;

  Duration _utcOffset;

  @override
  Duration get utcOffset => _utcOffset;

  @override
  DateTime now() => _now;

  @override
  DateTime toWallClock(DateTime value) {
    return value.toUtc().add(_utcOffset);
  }

  void advance(Duration duration) {
    _now = _now.add(duration);
  }

  void setNow(DateTime next) {
    _now = next;
  }

  void setTimeZone(String nextTimeZoneId, Duration nextOffset) {
    timeZoneId = nextTimeZoneId;
    _utcOffset = nextOffset;
  }
}

class RecordingPlatformBridge implements PlatformBridge {
  final List<PlatformTriggerRequest> scheduledTriggers = [];
  final List<String> canceledTriggerIds = [];
  final List<DueNotificationPayload> shownNormalNotifications = [];
  final List<DueNotificationPayload> shownStickyNotifications = [];
  final List<DueNotificationPayload> sentFollowUpNags = [];
  final List<String> canceledNotificationIds = [];
  final List<String> startedAlarmIds = [];
  final List<String> stoppedAlarmIds = [];
  final List<HealthCheckIssue> openedHealthCheckSettings = [];
  HealthCheckStatus healthCheckStatus = const HealthCheckStatus.healthy();

  @override
  Future<void> scheduleTrigger(PlatformTriggerRequest request) async {
    scheduledTriggers.add(request);
  }

  @override
  Future<void> cancelTrigger(String reminderId) async {
    canceledTriggerIds.add(reminderId);
  }

  @override
  Future<void> showNormalNotification(DueNotificationPayload payload) async {
    shownNormalNotifications.add(payload);
  }

  @override
  Future<void> showStickyNotification(DueNotificationPayload payload) async {
    shownStickyNotifications.add(payload);
  }

  @override
  Future<void> sendFollowUpNag(DueNotificationPayload payload) async {
    sentFollowUpNags.add(payload);
  }

  @override
  Future<void> cancelNotification(String reminderId) async {
    canceledNotificationIds.add(reminderId);
  }

  @override
  Future<void> startAlarmAlert(DueNotificationPayload payload) async {
    startedAlarmIds.add(payload.reminderId);
  }

  @override
  Future<void> stopAlarmAlert(String reminderId) async {
    stoppedAlarmIds.add(reminderId);
  }

  @override
  Future<HealthCheckStatus> getHealthCheckStatus() async {
    return healthCheckStatus;
  }

  @override
  Future<void> openHealthCheckSetting(HealthCheckIssue issue) async {
    openedHealthCheckSettings.add(issue);
  }

  @override
  Future<String?> consumeLaunchReminderId() async => null;

  @override
  Future<bool> isEndpointUrlAllowed(String url) async => true;

  @override
  void setNotificationTapHandler(
    Future<void> Function(String reminderId)? handler,
  ) {}

  @override
  void setHealthCheckChangedHandler(Future<void> Function()? handler) {}

  @override
  void setDatabaseChangedHandler(Future<void> Function()? handler) {}
}

void main() {
  sqfliteFfiInit();

  test('one-shot reminder stays Scheduled with no sticky notification until trigger time, then fires Due with Alarm and persists in SQLite', () async {
    final db = await AppDatabase.openForTesting(databaseFactoryFfi);
    addTearDown(db.close);

    final clock = FakeClock(DateTime(2026, 11, 29, 9, 0));
    final bridge = RecordingPlatformBridge();
    final coordinator = ReminderCoordinator(
      repository: SqliteReminderRepository(db),
      clock: clock,
      platformBridge: bridge,
    );
    await coordinator.initialize();

    final targetTime = DateTime(2026, 11, 30, 15, 0);
    final created = await coordinator.createOneShotReminder(
      OneShotReminderInput(
        title: 'pay tarumt fees',
        triggerAt: targetTime,
        alertMode: AlertMode.alarm,
        sticky: true,
      ),
    );

    expect(created.state, ReminderState.scheduled);
    expect(bridge.scheduledTriggers.map((t) => t.reminderId), [created.id]);
    expect(bridge.scheduledTriggers.single.triggerAt, targetTime);
    expect(bridge.shownStickyNotifications, isEmpty);
    expect(bridge.startedAlarmIds, isEmpty);

    clock.setNow(targetTime);
    await coordinator.fireDueReminders();

    expect(coordinator.dueReminders.map((r) => r.id), [created.id]);
    expect(coordinator.scheduledReminders, isEmpty);
    expect(bridge.shownStickyNotifications.map((n) => n.reminderId), [
      created.id,
    ]);
    expect(bridge.startedAlarmIds, [created.id]);

    // Reload from a fresh coordinator backed by the same SQLite database.
    final reloaded = ReminderCoordinator(
      repository: SqliteReminderRepository(db),
      clock: clock,
      platformBridge: bridge,
    );
    await reloaded.initialize();
    expect(reloaded.dueReminders.single.title, 'pay tarumt fees');
    expect(reloaded.dueReminders.single.state, ReminderState.due);
  });

  test('snoozing clears Sticky and Alarm immediately, preserves AlertMode on re-fire, and completing cancels trigger and notification', () async {
    final db = await AppDatabase.openForTesting(databaseFactoryFfi);
    addTearDown(db.close);

    final clock = FakeClock(DateTime(2026, 11, 30, 14, 50));
    final bridge = RecordingPlatformBridge();
    final coordinator = ReminderCoordinator(
      repository: SqliteReminderRepository(db),
      clock: clock,
      platformBridge: bridge,
    );
    await coordinator.initialize();

    final reminder = await coordinator.createOneShotReminder(
      OneShotReminderInput(
        title: 'pay tarumt fees',
        notes: 'student portal',
        triggerAt: DateTime(2026, 11, 30, 15, 0),
        alertMode: AlertMode.alarm,
        sticky: true,
      ),
    );

    clock.setNow(DateTime(2026, 11, 30, 15, 0));
    await coordinator.fireDueReminders();
    expect(bridge.shownStickyNotifications.length, 1);
    expect(bridge.startedAlarmIds.length, 1);

    final snoozed = await coordinator.snoozeReminder(
      reminder.id,
      const Duration(minutes: 15),
    );
    expect(snoozed.state, ReminderState.snoozed);
    expect(snoozed.snoozedUntil, DateTime(2026, 11, 30, 15, 15));
    expect(bridge.stoppedAlarmIds, [reminder.id]);
    expect(bridge.canceledNotificationIds, [reminder.id]);
    expect(coordinator.dueReminders, isEmpty);
    expect(coordinator.scheduledReminders.single.state, ReminderState.snoozed);
    expect(
      bridge.scheduledTriggers.last.triggerAt,
      DateTime(2026, 11, 30, 15, 15),
    );
    expect(bridge.scheduledTriggers.last.alertMode, AlertMode.alarm);

    // Should not re-fire early at 15:10.
    clock.setNow(DateTime(2026, 11, 30, 15, 10));
    await coordinator.fireDueReminders();
    expect(coordinator.dueReminders, isEmpty);

    // Re-fires at 15:15 preserving Alarm + Sticky.
    clock.setNow(DateTime(2026, 11, 30, 15, 15));
    await coordinator.fireDueReminders();
    expect(coordinator.dueReminders.single.id, reminder.id);
    expect(bridge.shownStickyNotifications.length, 2);
    expect(bridge.startedAlarmIds.length, 2);

    // Completing cancels trigger, notification, and alarm alert.
    final completed = await coordinator.completeReminder(reminder.id);
    expect(completed.state, ReminderState.completed);
    expect(coordinator.dueReminders, isEmpty);
    expect(coordinator.scheduledReminders, isEmpty);
    expect(bridge.canceledTriggerIds, [reminder.id]);
    expect(bridge.canceledNotificationIds.length, 2);
    expect(bridge.stoppedAlarmIds.length, 2);
  });

  test('editing a Due reminder clears old Sticky/Alarm alerts before applying updated delivery settings, and future edits return to Scheduled', () async {
    final db = await AppDatabase.openForTesting(databaseFactoryFfi);
    addTearDown(db.close);

    final clock = FakeClock(DateTime(2026, 11, 30, 10, 0));
    final bridge = RecordingPlatformBridge();
    final coordinator = ReminderCoordinator(
      repository: SqliteReminderRepository(db),
      clock: clock,
      platformBridge: bridge,
    );
    await coordinator.initialize();

    final reminder = await coordinator.createOneShotReminder(
      OneShotReminderInput(
        title: 'check email',
        triggerAt: DateTime(2026, 11, 30, 10, 5),
        alertMode: AlertMode.alarm,
        sticky: true,
      ),
    );

    clock.setNow(DateTime(2026, 11, 30, 10, 5));
    await coordinator.fireDueReminders();
    expect(bridge.shownStickyNotifications.length, 1);
    expect(bridge.startedAlarmIds.length, 1);

    // Downgrade Due reminder in-place from Alarm+Sticky to Normal non-sticky.
    final updatedInPlace = await coordinator.updateOneShotReminder(
      id: reminder.id,
      input: OneShotReminderInput(
        title: 'check email quietly',
        triggerAt: DateTime(2026, 11, 30, 10, 5),
        alertMode: AlertMode.normal,
        sticky: false,
      ),
    );
    expect(updatedInPlace.state, ReminderState.due);
    expect(bridge.stoppedAlarmIds, [reminder.id]);
    expect(bridge.canceledNotificationIds, [reminder.id]);
    expect(bridge.shownNormalNotifications.length, 1);
    expect(bridge.shownStickyNotifications.length, 1);

    final rescheduled = await coordinator.updateOneShotReminder(
      id: reminder.id,
      input: OneShotReminderInput(
        title: 'check email later',
        notes: 'evening check',
        triggerAt: DateTime(2026, 11, 30, 18, 0),
        alertMode: AlertMode.alarm,
        sticky: true,
      ),
    );

    expect(rescheduled.state, ReminderState.scheduled);
    expect(rescheduled.title, 'check email later');
    expect(bridge.canceledNotificationIds.length, 2);
    expect(
      bridge.scheduledTriggers.last.triggerAt,
      DateTime(2026, 11, 30, 18, 0),
    );
    expect(coordinator.dueReminders, isEmpty);
    expect(coordinator.scheduledReminders.single.id, reminder.id);
  });
}
