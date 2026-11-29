import 'package:flutter/services.dart';

import '../domain/platform_contracts.dart';

/// Live [PlatformBridge] backed by TooDoo's native Android MethodChannel.
class MethodChannelPlatformBridge implements PlatformBridge {
  MethodChannelPlatformBridge({MethodChannel? channel})
    : _channel =
          channel ?? const MethodChannel('com.chamherman.toodoo/platform') {
    _channel.setMethodCallHandler(_handleIncomingCall);
  }

  final MethodChannel _channel;
  Future<void> Function(String reminderId)? _tapHandler;
  Future<void> Function()? _healthCheckChangedHandler;
  Future<void> Function()? _databaseChangedHandler;
  String? _bufferedTapReminderId;

  Future<dynamic> _handleIncomingCall(MethodCall call) async {
    if (call.method == 'onNotificationTapped') {
      final args = call.arguments as Map?;
      final reminderId = (args?['reminderId'] as String?)?.trim();
      if (reminderId != null && reminderId.isNotEmpty) {
        if (_tapHandler != null) {
          await _tapHandler!(reminderId);
        } else {
          _bufferedTapReminderId = reminderId;
        }
      }
    } else if (call.method == 'onHealthCheckChanged') {
      await _healthCheckChangedHandler?.call();
    } else if (call.method == 'onDatabaseUpdated') {
      await _databaseChangedHandler?.call();
    }
    return null;
  }

  Future<void> _invokeDue(String method, DueNotificationPayload payload) {
    return _channel.invokeMethod<void>(method, {
      'reminderId': payload.reminderId,
      'title': payload.title,
      'alertMode': payload.alertMode.storageKey,
      'sticky': payload.sticky,
      'missedCount': payload.missedCount,
      'silent': payload.silent,
      'maskOnLockScreen': payload.maskOnLockScreen,
      'lockScreenTitle': payload.lockScreenTitle,
      'chimeId': payload.chimeId,
      'vibrationOnly': payload.vibrationOnly,
    });
  }

  Future<void> _invokeWithReminderId(String method, String reminderId) {
    return _channel.invokeMethod<void>(method, {'reminderId': reminderId});
  }

  @override
  Future<void> scheduleTrigger(PlatformTriggerRequest request) async {
    await _channel.invokeMethod<void>('scheduleTrigger', {
      'reminderId': request.reminderId,
      'title': request.title,
      'triggerAtMillis': request.triggerAt.millisecondsSinceEpoch,
      'alertMode': request.alertMode.storageKey,
      'sticky': request.sticky,
      'maskOnLockScreen': request.maskOnLockScreen,
      'chimeId': request.chimeId,
      'vibrationOnly': request.vibrationOnly,
    });
  }

  @override
  Future<void> cancelTrigger(String reminderId) =>
      _invokeWithReminderId('cancelTrigger', reminderId);

  @override
  Future<void> showNormalNotification(DueNotificationPayload payload) =>
      _invokeDue('showNormalNotification', payload);

  @override
  Future<void> showStickyNotification(DueNotificationPayload payload) =>
      _invokeDue('showStickyNotification', payload);

  @override
  Future<void> sendFollowUpNag(DueNotificationPayload payload) =>
      _invokeDue('sendFollowUpNag', payload);

  @override
  Future<void> cancelNotification(String reminderId) =>
      _invokeWithReminderId('cancelNotification', reminderId);

  @override
  Future<void> startAlarmAlert(DueNotificationPayload payload) =>
      _invokeDue('startAlarmAlert', payload);

  @override
  Future<void> stopAlarmAlert(String reminderId) =>
      _invokeWithReminderId('stopAlarmAlert', reminderId);

  @override
  Future<HealthCheckStatus> getHealthCheckStatus() async {
    final result = await _channel.invokeMapMethod<String, dynamic>(
      'getHealthCheckStatus',
    );
    if (result == null) {
      return const HealthCheckStatus.healthy();
    }
    return HealthCheckStatus(
      notificationsGranted: (result['notificationsGranted'] as bool?) ?? true,
      exactAlarmsAllowed: (result['exactAlarmsAllowed'] as bool?) ?? true,
      batteryOptimizationExempt:
          (result['batteryOptimizationExempt'] as bool?) ?? true,
      oemManufacturer: (result['oemManufacturer'] as String?) ?? '',
      oemGuidance: (result['oemGuidance'] as String?) ?? '',
    );
  }

  @override
  Future<void> openHealthCheckSetting(HealthCheckIssue issue) async {
    await _channel.invokeMethod<void>('openHealthCheckSetting', {
      'issue': issue.name,
    });
  }

  @override
  Future<String?> consumeLaunchReminderId() {
    return _channel.invokeMethod<String>('consumeLaunchReminderId');
  }

  @override
  Future<bool> isEndpointUrlAllowed(String url) async {
    final allowed = await _channel.invokeMethod<bool>('isEndpointUrlAllowed', {
      'url': url,
    });
    return allowed ?? false;
  }

  @override
  void setNotificationTapHandler(
    Future<void> Function(String reminderId)? handler,
  ) {
    _tapHandler = handler;
    final buffered = _bufferedTapReminderId;
    if (handler != null && buffered != null) {
      _bufferedTapReminderId = null;
      handler(buffered);
    }
  }

  @override
  void setHealthCheckChangedHandler(Future<void> Function()? handler) {
    _healthCheckChangedHandler = handler;
  }

  @override
  void setDatabaseChangedHandler(Future<void> Function()? handler) {
    _databaseChangedHandler = handler;
  }
}
