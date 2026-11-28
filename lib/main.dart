import 'package:flutter/material.dart';

import 'src/app.dart';
import 'src/application/reminder_coordinator.dart';
import 'src/data/app_database.dart';
import 'src/data/reminder_repository.dart';
import 'src/domain/platform_contracts.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final database = await AppDatabase.openDefault();
  final coordinator = ReminderCoordinator(
    repository: SqliteReminderRepository(database),
    clock: const SystemClock(),
    platformBridge: const NoopPlatformBridge(),
    secureStorage: MemorySecureStorage(),
  );
  await coordinator.initialize();
  runApp(TooDooApp(coordinator: coordinator));
}
