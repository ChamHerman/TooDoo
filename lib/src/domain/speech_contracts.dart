/// Lifecycle states reported by the strict on-device speech recognizer bridge.
enum SpeechStatus {
  idle('idle'),
  permissionPending('permission_pending'),
  listening('listening'),
  offlinePackMissing('offline_pack_missing'),
  permissionDenied('permission_denied'),
  error('error');

  const SpeechStatus(this.wireKey);

  /// Wire identifier exchanged with the Android MethodChannel.
  final String wireKey;

  static SpeechStatus fromWire(String? raw) {
    for (final value in SpeechStatus.values) {
      if (value.wireKey == raw) {
        return value;
      }
    }
    return SpeechStatus.error;
  }
}

/// Event pushed by [SpeechBridge] as partial/final transcripts or status updates arrive.
class SpeechEvent {
  const SpeechEvent({
    required this.status,
    this.transcript = '',
    this.isFinal = false,
    this.message,
  });

  final SpeechStatus status;
  final String transcript;
  final bool isFinal;
  final String? message;
}

/// Contract for streaming strict on-device speech-to-text into the Assistant sheet.
abstract interface class SpeechBridge {
  Stream<SpeechEvent> get events;

  Future<SpeechStatus> startListening();

  Future<void> stopListening();

  Future<void> openOfflineSpeechPackSettings();

  Future<void> openAppSettings();

  void dispose();
}

/// Safe no-op speech bridge used on non-Android platforms or tests without audio hardware.
class NoopSpeechBridge implements SpeechBridge {
  const NoopSpeechBridge();

  @override
  Stream<SpeechEvent> get events => const Stream<SpeechEvent>.empty();

  @override
  Future<SpeechStatus> startListening() async =>
      SpeechStatus.offlinePackMissing;

  @override
  Future<void> stopListening() async {}

  @override
  Future<void> openOfflineSpeechPackSettings() async {}

  @override
  Future<void> openAppSettings() async {}

  @override
  void dispose() {}
}
