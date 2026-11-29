import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'src/app.dart';
import 'src/application/reminder_coordinator.dart';
import 'src/data/app_database.dart';
import 'src/data/reminder_repository.dart';
import 'src/domain/platform_contracts.dart';
import 'src/domain/speech_contracts.dart';
import 'src/platform/method_channel_platform_bridge.dart';
import 'src/platform/method_channel_secure_storage.dart';
import 'src/platform/method_channel_speech_bridge.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final database = await AppDatabase.openDefault();
  final isAndroid = !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  final PlatformBridge platformBridge = isAndroid
      ? MethodChannelPlatformBridge()
      : const NoopPlatformBridge();
  final SecureStorage secureStorage = isAndroid
      ? MethodChannelSecureStorage()
      : MemorySecureStorage();
  final SpeechBridge speechBridge = isAndroid
      ? MethodChannelSpeechBridge()
      : const NoopSpeechBridge();
  final coordinator = ReminderCoordinator(
    repository: SqliteReminderRepository(database),
    clock: const SystemClock(),
    platformBridge: platformBridge,
    secureStorage: secureStorage,
    speechBridge: speechBridge,
  );
  await coordinator.initialize();
  runApp(TooDooApp(coordinator: coordinator));
}
