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

/// Notification metadata sent to native OS presentation APIs when Due.
class DueNotificationPayload {
  const DueNotificationPayload({
    required this.reminderId,
    required this.title,
    required this.alertMode,
    required this.sticky,
    this.missedCount = 1,
    this.silent = false,
  });

  final String reminderId;
  final String title;
  final AlertMode alertMode;
  final bool sticky;
  final int missedCount;
  final bool silent;
}

/// Bridge to native OS alarm and notification APIs.
abstract interface class PlatformBridge {
  Future<void> scheduleTrigger(PlatformTriggerRequest request);
  Future<void> cancelTrigger(String reminderId);
  Future<void> showNormalNotification(DueNotificationPayload payload);
  Future<void> showStickyNotification(DueNotificationPayload payload);
  Future<void> sendFollowUpNag(DueNotificationPayload payload);
  Future<void> cancelNotification(String reminderId);
  Future<void> startAlarmAlert(DueNotificationPayload payload);
  Future<void> stopAlarmAlert(String reminderId);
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
