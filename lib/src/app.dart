import 'package:flutter/material.dart';

import 'application/reminder_coordinator.dart';
import 'domain/app_preferences.dart';
import 'ui/home_screen.dart';
import 'ui/toodoo_theme.dart';

/// Root widget wiring [ReminderCoordinator] into the low-glare retro theme.
class TooDooApp extends StatefulWidget {
  const TooDooApp({super.key, required this.coordinator});

  final ReminderCoordinator coordinator;

  @override
  State<TooDooApp> createState() => _TooDooAppState();
}

class _TooDooAppState extends State<TooDooApp> {
  late final ValueNotifier<RetroPalette> _paletteNotifier;

  @override
  void initState() {
    super.initState();
    _paletteNotifier = ValueNotifier(widget.coordinator.preferences.palette);
    widget.coordinator.addListener(_syncPalette);
  }

  @override
  void didUpdateWidget(covariant TooDooApp oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.coordinator != widget.coordinator) {
      oldWidget.coordinator.removeListener(_syncPalette);
      widget.coordinator.addListener(_syncPalette);
      _syncPalette();
    }
  }

  @override
  void dispose() {
    widget.coordinator.removeListener(_syncPalette);
    _paletteNotifier.dispose();
    super.dispose();
  }

  void _syncPalette() {
    final next = widget.coordinator.preferences.palette;
    if (_paletteNotifier.value != next) {
      _paletteNotifier.value = next;
    }
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<RetroPalette>(
      valueListenable: _paletteNotifier,
      builder: (context, palette, _) {
        final accent = paletteAccentColor(palette);
        return MaterialApp(
          title: 'TooDoo',
          debugShowCheckedModeBanner: false,
          theme: TooDooTheme.build(accent: accent),
          home: HomeScreen(coordinator: widget.coordinator),
        );
      },
    );
  }
}
