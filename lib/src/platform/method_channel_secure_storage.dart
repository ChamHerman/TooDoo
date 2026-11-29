import 'package:flutter/services.dart';

import '../domain/platform_contracts.dart';

/// Live [SecureStorage] backed by Android Keystore AES-256-GCM over MethodChannel.
class MethodChannelSecureStorage implements SecureStorage {
  MethodChannelSecureStorage({MethodChannel? channel})
    : _channel =
          channel ??
          const MethodChannel('com.chamherman.toodoo/secure_storage');

  final MethodChannel _channel;

  @override
  Future<void> writeSecret(String key, String value) async {
    await _channel.invokeMethod<void>('writeSecret', {
      'key': key,
      'value': value,
    });
  }

  @override
  Future<String?> readSecret(String key) {
    return _channel.invokeMethod<String>('readSecret', {'key': key});
  }

  @override
  Future<void> deleteSecret(String key) async {
    await _channel.invokeMethod<void>('deleteSecret', {'key': key});
  }

  @override
  Future<void> deleteAllSecrets() async {
    await _channel.invokeMethod<void>('deleteAllSecrets');
  }
}
