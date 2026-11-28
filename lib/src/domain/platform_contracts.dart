import 'reminder.dart';

/// Clock abstraction for deterministic scheduling and testing.
abstract interface class Clock {
  DateTime now();
  String get timeZoneId;
}

/// Production wall-clock implementation backed by the device OS clock.
class SystemClock implements Clock {
  const SystemClock();

  @override
  DateTime now() => DateTime.now();

  @override
  String get timeZoneId => DateTime.now().timeZoneName;
}

/// Permissions or battery conditions that degrade reliable delivery.
enum HealthCheckIssue {
  notificationsDenied,
  exactAlarmsDenied,
  batteryOptimizationActive,
}

/// Aggregated device permission and battery optimization health status.
class HealthCheckStatus {
  const HealthCheckStatus(this.issues);

  const HealthCheckStatus.healthy() : issues = const [];

  final List<HealthCheckIssue> issues;

  bool get isHealthy => issues.isEmpty;
}

/// Payload requesting an exact or fallback OS trigger registration.
class PlatformTriggerRequest {
  const PlatformTriggerRequest({
    required this.reminderId,
    required this.triggerAt,
    required this.alertMode,
    required this.sticky,
  });

  final String reminderId;
  final DateTime triggerAt;
  final AlertMode alertMode;
  final bool sticky;
}

/// Notification metadata sent to native OS presentation APIs.
class StickyNotificationPayload {
  const StickyNotificationPayload({
    required this.reminderId,
    required this.title,
    required this.alertMode,
    required this.sticky,
    this.missedCount = 1,
    this.maskOnLockScreen = false,
  });

  final String reminderId;
  final String title;
  final AlertMode alertMode;
  final bool sticky;
  final int missedCount;
  final bool maskOnLockScreen;
}

/// Bridge to native OS alarm, notification, and health-check APIs.
abstract interface class PlatformBridge {
  Future<void> scheduleTrigger(PlatformTriggerRequest request);
  Future<void> cancelTrigger(String reminderId);
  Future<void> showNormalNotification(StickyNotificationPayload payload);
  Future<void> showStickyNotification(StickyNotificationPayload payload);
  Future<void> cancelNotification(String reminderId);
  Future<void> startAlarmAlert(StickyNotificationPayload payload);
  Future<void> stopAlarmAlert(String reminderId);
  Future<HealthCheckStatus> getHealthCheckStatus();
  Future<void> openHealthCheckSetting(HealthCheckIssue issue);
}

/// Default no-op platform bridge used before native Android channels attach.
class NoopPlatformBridge implements PlatformBridge {
  const NoopPlatformBridge();

  @override
  Future<void> scheduleTrigger(PlatformTriggerRequest request) async {}

  @override
  Future<void> cancelTrigger(String reminderId) async {}

  @override
  Future<void> showNormalNotification(StickyNotificationPayload payload) async {}

  @override
  Future<void> showStickyNotification(StickyNotificationPayload payload) async {}

  @override
  Future<void> cancelNotification(String reminderId) async {}

  @override
  Future<void> startAlarmAlert(StickyNotificationPayload payload) async {}

  @override
  Future<void> stopAlarmAlert(String reminderId) async {}

  @override
  Future<HealthCheckStatus> getHealthCheckStatus() async {
    return const HealthCheckStatus.healthy();
  }

  @override
  Future<void> openHealthCheckSetting(HealthCheckIssue issue) async {}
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
