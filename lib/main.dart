import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'src/app.dart';
import 'src/application/reminder_coordinator.dart';
import 'src/data/app_database.dart';
import 'src/data/reminder_repository.dart';
import 'src/domain/platform_contracts.dart';
import 'src/platform/method_channel_platform_bridge.dart';
import 'src/platform/method_channel_secure_storage.dart';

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
  final coordinator = ReminderCoordinator(
    repository: SqliteReminderRepository(database),
    clock: const SystemClock(),
    platformBridge: platformBridge,
    secureStorage: secureStorage,
  );
  await coordinator.initialize();
  runApp(TooDooApp(coordinator: coordinator));
}
