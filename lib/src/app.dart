import 'package:flutter/material.dart';

import 'application/reminder_coordinator.dart';
import 'ui/home_screen.dart';
import 'ui/toodoo_theme.dart';

/// Root Flutter widget wiring [ReminderCoordinator] into the low-glare UI.
class TooDooApp extends StatelessWidget {
  const TooDooApp({super.key, required this.coordinator});

  final ReminderCoordinator coordinator;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'TooDoo',
      debugShowCheckedModeBanner: false,
      theme: TooDooTheme.build(),
      home: HomeScreen(coordinator: coordinator),
    );
  }
}
