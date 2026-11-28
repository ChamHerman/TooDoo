import 'package:flutter/material.dart';

import '../domain/app_preferences.dart';

/// Low-glare charcoal dark-grey color tokens avoiding pure black and pure white.
abstract final class TooDooColors {
  static const Color canvas = Color(0xFF131417);
  static const Color surface = Color(0xFF1C1E23);
  static const Color surfaceElevated = Color(0xFF23262D);
  static const Color border = Color(0xFF2B2E36);
  static const Color textPrimary = Color(0xFFCFD3DA);
  static const Color textMuted = Color(0xFF7E8591);

  static const Color amberAccent = Color(0xFFC89452);
  static const Color sageAccent = Color(0xFF6BA882);
  static const Color slateAccent = Color(0xFF6E95B8);
  static const Color urgencyCoral = Color(0xFFC46A6A);
}

/// Maps a persisted [RetroPalette] choice to its low-glare accent [Color].
Color paletteAccentColor(RetroPalette palette) => Color(palette.accentArgb);

/// Builds the low-glare retro dark theme for TooDoo.
abstract final class TooDooTheme {
  static const TextStyle monoNumeric = TextStyle(
    fontFamily: 'monospace',
    fontFeatures: [FontFeature.tabularFigures()],
    color: TooDooColors.textPrimary,
  );

  static ThemeData build({Color accent = TooDooColors.amberAccent}) {
    final colorScheme = ColorScheme.dark(
      primary: accent,
      onPrimary: TooDooColors.canvas,
      secondary: accent,
      onSecondary: TooDooColors.canvas,
      surface: TooDooColors.surface,
      onSurface: TooDooColors.textPrimary,
      error: TooDooColors.urgencyCoral,
      onError: TooDooColors.canvas,
    );

    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      colorScheme: colorScheme,
      scaffoldBackgroundColor: TooDooColors.canvas,
      dividerColor: TooDooColors.border,
      cardColor: TooDooColors.surface,
      textTheme: const TextTheme(
        titleLarge: TextStyle(
          color: TooDooColors.textPrimary,
          fontSize: 18,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.4,
        ),
        titleMedium: TextStyle(
          color: TooDooColors.textPrimary,
          fontSize: 15,
          fontWeight: FontWeight.w600,
        ),
        bodyMedium: TextStyle(
          color: TooDooColors.textPrimary,
          fontSize: 14,
        ),
        bodySmall: TextStyle(
          color: TooDooColors.textMuted,
          fontSize: 12,
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: TooDooColors.surfaceElevated,
        hintStyle: const TextStyle(color: TooDooColors.textMuted),
        labelStyle: const TextStyle(color: TooDooColors.textMuted),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: TooDooColors.border),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: BorderSide(color: accent),
        ),
      ),
    );
  }
}
