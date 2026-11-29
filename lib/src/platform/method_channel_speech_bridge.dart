import 'dart:async';

import 'package:flutter/services.dart';

import '../domain/speech_contracts.dart';

/// MethodChannel client for TooDoo's strict on-device Android speech recognizer.
class MethodChannelSpeechBridge implements SpeechBridge {
  MethodChannelSpeechBridge({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(channelName) {
    _channel.setMethodCallHandler(_handleIncomingCall);
  }

  static const String channelName = 'com.chamherman.toodoo/speech';

  final MethodChannel _channel;
  final StreamController<SpeechEvent> _events =
      StreamController<SpeechEvent>.broadcast();
  bool _disposed = false;

  @override
  Stream<SpeechEvent> get events => _events.stream;

  @override
  Future<SpeechStatus> startListening() async {
    try {
      final raw = await _channel.invokeMethod<String>('startListening');
      return SpeechStatus.fromWire(raw);
    } on PlatformException catch (err) {
      return SpeechStatus.fromWire(err.code);
    } on MissingPluginException {
      return SpeechStatus.offlinePackMissing;
    }
  }

  @override
  Future<void> stopListening() async {
    try {
      await _channel.invokeMethod<void>('stopListening');
    } on MissingPluginException {
      // Safe no-op in non-plugin environments.
    }
  }

  @override
  Future<void> openOfflineSpeechPackSettings() async {
    try {
      await _channel.invokeMethod<void>('openOfflineSpeechPackSettings');
    } on MissingPluginException {
      // Safe no-op in non-plugin environments.
    }
  }

  Future<void> _handleIncomingCall(MethodCall call) async {
    if (_disposed) {
      return;
    }
    final args = call.arguments as Map<Object?, Object?>?;
    switch (call.method) {
      case 'onSpeechResult':
        final transcript = args?['transcript'] as String? ?? '';
        final isFinal = args?['isFinal'] as bool? ?? false;
        _events.add(
          SpeechEvent(
            status: isFinal ? SpeechStatus.idle : SpeechStatus.listening,
            transcript: transcript,
            isFinal: isFinal,
          ),
        );
      case 'onSpeechStatus':
        final status = SpeechStatus.fromWire(args?['status'] as String?);
        final message = args?['message'] as String?;
        _events.add(SpeechEvent(status: status, message: message));
    }
  }

  @override
  void dispose() {
    if (_disposed) {
      return;
    }
    _disposed = true;
    _channel.setMethodCallHandler(null);
    _events.close();
  }
}
