import 'package:flutter/material.dart';

import 'application/reminder_coordinator.dart';
import 'ui/home_screen.dart';
import 'ui/toodoo_theme.dart';

/// Root widget wiring [ReminderCoordinator] into the low-glare retro theme.
class TooDooApp extends StatelessWidget {
  const TooDooApp({super.key, required this.coordinator});

  final ReminderCoordinator coordinator;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: coordinator,
      builder: (context, _) {
        final accent = paletteAccentColor(coordinator.preferences.palette);
        return MaterialApp(
          title: 'TooDoo',
          debugShowCheckedModeBanner: false,
          theme: TooDooTheme.build(accent: accent),
          home: HomeScreen(coordinator: coordinator),
        );
      },
    );
  }
}
