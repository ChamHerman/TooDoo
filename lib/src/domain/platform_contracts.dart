import 'reminder.dart';

/// Clock abstraction for deterministic scheduling and testing.
abstract interface class Clock {
  DateTime now();
  String get timeZoneId;
  Duration get utcOffset;

  /// Converts an instant [value] into wall-clock components in the current zone.
  DateTime toWallClock(DateTime value);
}

/// Production wall-clock implementation backed by the device OS clock.
class SystemClock implements Clock {
  const SystemClock();

  @override
  DateTime now() => DateTime.now();

  @override
  String get timeZoneId => DateTime.now().timeZoneName;

  @override
  Duration get utcOffset => DateTime.now().timeZoneOffset;

  @override
  DateTime toWallClock(DateTime value) => value.toLocal();
}

/// Readiness issue detected during an OS Health Check.
enum HealthCheckIssue {
  notificationsDenied,
  exactAlarmsDenied,
  batteryOptimizationEnabled,
}

/// Snapshot of OS permission and power readiness reported by [PlatformBridge].
class HealthCheckStatus {
  const HealthCheckStatus({
    this.notificationsGranted = true,
    this.exactAlarmsAllowed = true,
    this.batteryOptimizationExempt = true,
    this.oemManufacturer = '',
    this.oemGuidance = '',
  });

  const HealthCheckStatus.healthy() : this();

  final bool notificationsGranted;
  final bool exactAlarmsAllowed;
  final bool batteryOptimizationExempt;
  final String oemManufacturer;
  final String oemGuidance;

  /// Ordered list of missing OS readiness gates.
  List<HealthCheckIssue> get issues => [
    if (!notificationsGranted) HealthCheckIssue.notificationsDenied,
    if (!exactAlarmsAllowed) HealthCheckIssue.exactAlarmsDenied,
    if (!batteryOptimizationExempt) HealthCheckIssue.batteryOptimizationEnabled,
  ];

  bool get isHealthy => issues.isEmpty;

  @override
  bool operator ==(Object other) {
    return other is HealthCheckStatus &&
        other.notificationsGranted == notificationsGranted &&
        other.exactAlarmsAllowed == exactAlarmsAllowed &&
        other.batteryOptimizationExempt == batteryOptimizationExempt &&
        other.oemManufacturer == oemManufacturer &&
        other.oemGuidance == oemGuidance;
  }

  @override
  int get hashCode => Object.hash(
    notificationsGranted,
    exactAlarmsAllowed,
    batteryOptimizationExempt,
    oemManufacturer,
    oemGuidance,
  );
}

/// Payload requesting an exact or fallback OS trigger registration.
class PlatformTriggerRequest {
  const PlatformTriggerRequest({
    required this.reminderId,
    required this.triggerAt,
    required this.alertMode,
    required this.sticky,
    this.title = '',
    this.maskOnLockScreen = false,
    this.chimeId = 'classic_beep',
    this.vibrationOnly = false,
  });

  final String reminderId;
  final DateTime triggerAt;
  final AlertMode alertMode;
  final bool sticky;
  final String title;
  final bool maskOnLockScreen;
  final String chimeId;
  final bool vibrationOnly;
}

/// Notification metadata sent to native OS presentation APIs when Due.
class DueNotificationPayload {
  const DueNotificationPayload({
    required this.reminderId,
    required this.title,
    required this.alertMode,
    required this.sticky,
    this.missedCount = 1,
    this.silent = false,
    this.maskOnLockScreen = false,
    this.chimeId = 'classic_beep',
    this.vibrationOnly = false,
  });

  final String reminderId;
  final String title;
  final AlertMode alertMode;
  final bool sticky;
  final int missedCount;
  final bool silent;
  final bool maskOnLockScreen;
  final String chimeId;
  final bool vibrationOnly;

  /// Title rendered on a locked screen respecting privacy masking preference.
  String get lockScreenTitle => maskOnLockScreen ? '1 Reminder Due' : title;
}

/// Bridge to native OS alarm, notification, and readiness APIs.
abstract interface class PlatformBridge {
  Future<void> scheduleTrigger(PlatformTriggerRequest request);
  Future<void> cancelTrigger(String reminderId);
  Future<void> showNormalNotification(DueNotificationPayload payload);
  Future<void> showStickyNotification(DueNotificationPayload payload);
  Future<void> sendFollowUpNag(DueNotificationPayload payload);
  Future<void> cancelNotification(String reminderId);
  Future<void> startAlarmAlert(DueNotificationPayload payload);
  Future<void> stopAlarmAlert(String reminderId);
  Future<HealthCheckStatus> getHealthCheckStatus();
  Future<void> openHealthCheckSetting(HealthCheckIssue issue);
  Future<String?> consumeLaunchReminderId();
  Future<bool> isEndpointUrlAllowed(String url);
  void setNotificationTapHandler(
    Future<void> Function(String reminderId)? handler,
  );
  void setHealthCheckChangedHandler(Future<void> Function()? handler);
  void setDatabaseChangedHandler(Future<void> Function()? handler);
}

/// Default no-op platform bridge used before native Android channels attach.
class NoopPlatformBridge implements PlatformBridge {
  const NoopPlatformBridge();

  @override
  Future<void> scheduleTrigger(PlatformTriggerRequest request) async {}

  @override
  Future<void> cancelTrigger(String reminderId) async {}

  @override
  Future<void> showNormalNotification(DueNotificationPayload payload) async {}

  @override
  Future<void> showStickyNotification(DueNotificationPayload payload) async {}

  @override
  Future<void> sendFollowUpNag(DueNotificationPayload payload) async {}

  @override
  Future<void> cancelNotification(String reminderId) async {}

  @override
  Future<void> startAlarmAlert(DueNotificationPayload payload) async {}

  @override
  Future<void> stopAlarmAlert(String reminderId) async {}

  @override
  Future<HealthCheckStatus> getHealthCheckStatus() async {
    return const HealthCheckStatus.healthy();
  }

  @override
  Future<void> openHealthCheckSetting(HealthCheckIssue issue) async {}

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

/// Hardware-backed secure storage contract for BYOK credentials.
abstract interface class SecureStorage {
  Future<void> writeSecret(String key, String value);
  Future<String?> readSecret(String key);
  Future<void> deleteSecret(String key);
  Future<void> deleteAllSecrets();
}

/// In-memory [SecureStorage] for Seam 1 testing and isolated runs.
class MemorySecureStorage implements SecureStorage {
  final Map<String, String> _secrets = {};

  @override
  Future<void> writeSecret(String key, String value) async {
    _secrets[key] = value;
  }

  @override
  Future<String?> readSecret(String key) async => _secrets[key];

  @override
  Future<void> deleteSecret(String key) async {
    _secrets.remove(key);
  }

  @override
  Future<void> deleteAllSecrets() async {
    _secrets.clear();
  }
}
