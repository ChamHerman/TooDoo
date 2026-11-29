import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'src/app.dart';
import 'src/application/reminder_coordinator.dart';
import 'src/data/app_database.dart';
import 'src/data/reminder_repository.dart';
import 'src/domain/platform_contracts.dart';
import 'src/platform/method_channel_platform_bridge.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final database = await AppDatabase.openDefault();
  final PlatformBridge platformBridge =
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android
      ? MethodChannelPlatformBridge()
      : const NoopPlatformBridge();
  final coordinator = ReminderCoordinator(
    repository: SqliteReminderRepository(database),
    clock: const SystemClock(),
    platformBridge: platformBridge,
  );
  await coordinator.initialize();
  runApp(TooDooApp(coordinator: coordinator));
}
