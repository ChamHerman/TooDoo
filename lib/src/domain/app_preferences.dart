import 'reminder.dart';

/// Shared ARGB hex constants for low-glare retro accent palettes.
abstract final class RetroPaletteArgb {
  static const int mutedAmber = 0xFFC89452;
  static const int sagePhosphor = 0xFF6BA882;
  static const int slateIce = 0xFF6E95B8;
}

/// Built-in low-glare retro accent palettes matching TooDoo's charcoal theme.
enum RetroPalette {
  mutedAmber('muted_amber', 'Muted Amber', RetroPaletteArgb.mutedAmber),
  sagePhosphor('sage_phosphor', 'Sage Phosphor', RetroPaletteArgb.sagePhosphor),
  slateIce('slate_ice', 'Slate Ice', RetroPaletteArgb.slateIce);

  const RetroPalette(this.storageKey, this.label, this.accentArgb);

  final String storageKey;
  final String label;
  final int accentArgb;

  static RetroPalette fromStorageKey(String raw) =>
      enumByStorageKey(values, (v) => v.storageKey, raw, 'RetroPalette');
}

/// Built-in low-glare digital chime options for Due Reminders.
enum BuiltInChime {
  classicBeep('classic_beep', 'Classic Beep'),
  softPulse('soft_pulse', 'Soft Pulse'),
  phosphorBell('phosphor_bell', 'Phosphor Bell'),
  retroRadar('retro_radar', 'Retro Radar');

  const BuiltInChime(this.storageKey, this.label);

  final String storageKey;
  final String label;

  static BuiltInChime fromStorageKey(String raw) =>
      enumByStorageKey(values, (v) => v.storageKey, raw, 'BuiltInChime');
}

/// Non-secret user preferences stored locally in SQLite and JSON backups.
class AppPreferences {
  const AppPreferences({
    this.palette = RetroPalette.mutedAmber,
    this.defaultAlertMode = AlertMode.normal,
    this.defaultStickyForNormal = false,
    this.defaultStickyForAlarm = false,
    this.defaultFollowUpNagMaxCount = FollowUpNagConfig.defaultMaxCount,
    this.selectedChime = BuiltInChime.classicBeep,
    this.vibrationOnly = false,
    this.maskLockScreen = false,
  });

  final RetroPalette palette;
  final AlertMode defaultAlertMode;
  final bool defaultStickyForNormal;
  final bool defaultStickyForAlarm;
  final int defaultFollowUpNagMaxCount;
  final BuiltInChime selectedChime;
  final bool vibrationOnly;
  final bool maskLockScreen;

  /// Returns the configured default [Sticky] setting for [mode].
  bool defaultStickyFor(AlertMode mode) {
    return mode == AlertMode.alarm
        ? defaultStickyForAlarm
        : defaultStickyForNormal;
  }

  /// Validates numeric preference invariants before saving.
  void validate() {
    if (defaultFollowUpNagMaxCount < 1) {
      throw ArgumentError('Default Follow-Up Nag max count must be at least 1');
    }
  }

  AppPreferences copyWith({
    RetroPalette? palette,
    AlertMode? defaultAlertMode,
    bool? defaultStickyForNormal,
    bool? defaultStickyForAlarm,
    int? defaultFollowUpNagMaxCount,
    BuiltInChime? selectedChime,
    bool? vibrationOnly,
    bool? maskLockScreen,
  }) {
    return AppPreferences(
      palette: palette ?? this.palette,
      defaultAlertMode: defaultAlertMode ?? this.defaultAlertMode,
      defaultStickyForNormal:
          defaultStickyForNormal ?? this.defaultStickyForNormal,
      defaultStickyForAlarm:
          defaultStickyForAlarm ?? this.defaultStickyForAlarm,
      defaultFollowUpNagMaxCount:
          defaultFollowUpNagMaxCount ?? this.defaultFollowUpNagMaxCount,
      selectedChime: selectedChime ?? this.selectedChime,
      vibrationOnly: vibrationOnly ?? this.vibrationOnly,
      maskLockScreen: maskLockScreen ?? this.maskLockScreen,
    );
  }

  @override
  bool operator ==(Object other) {
    return other is AppPreferences &&
        other.palette == palette &&
        other.defaultAlertMode == defaultAlertMode &&
        other.defaultStickyForNormal == defaultStickyForNormal &&
        other.defaultStickyForAlarm == defaultStickyForAlarm &&
        other.defaultFollowUpNagMaxCount == defaultFollowUpNagMaxCount &&
        other.selectedChime == selectedChime &&
        other.vibrationOnly == vibrationOnly &&
        other.maskLockScreen == maskLockScreen;
  }

  @override
  int get hashCode => Object.hash(
    palette,
    defaultAlertMode,
    defaultStickyForNormal,
    defaultStickyForAlarm,
    defaultFollowUpNagMaxCount,
    selectedChime,
    vibrationOnly,
    maskLockScreen,
  );

  Map<String, Object?> toSqlMap() {
    return {
      'id': 1,
      'palette': palette.storageKey,
      'default_alert_mode': defaultAlertMode.storageKey,
      'default_sticky_normal': defaultStickyForNormal ? 1 : 0,
      'default_sticky_alarm': defaultStickyForAlarm ? 1 : 0,
      'default_follow_up_nag_max_count': defaultFollowUpNagMaxCount,
      'selected_chime': selectedChime.storageKey,
      'vibration_only': vibrationOnly ? 1 : 0,
      'mask_lock_screen': maskLockScreen ? 1 : 0,
    };
  }

  factory AppPreferences.fromSqlMap(Map<String, Object?> map) {
    final maxCount = map['default_follow_up_nag_max_count']! as int;
    final prefs = AppPreferences(
      palette: RetroPalette.fromStorageKey(map['palette']! as String),
      defaultAlertMode: AlertMode.fromStorageKey(
        map['default_alert_mode']! as String,
      ),
      defaultStickyForNormal: (map['default_sticky_normal']! as int) == 1,
      defaultStickyForAlarm: (map['default_sticky_alarm']! as int) == 1,
      defaultFollowUpNagMaxCount: maxCount,
      selectedChime: BuiltInChime.fromStorageKey(
        map['selected_chime']! as String,
      ),
      vibrationOnly: (map['vibration_only']! as int) == 1,
      maskLockScreen: (map['mask_lock_screen']! as int) == 1,
    );
    prefs.validate();
    return prefs;
  }

  Map<String, Object?> toJsonMap() {
    return {
      'palette': palette.storageKey,
      'defaultAlertMode': defaultAlertMode.storageKey,
      'defaultStickyForNormal': defaultStickyForNormal,
      'defaultStickyForAlarm': defaultStickyForAlarm,
      'defaultFollowUpNagMaxCount': defaultFollowUpNagMaxCount,
      'selectedChime': selectedChime.storageKey,
      'vibrationOnly': vibrationOnly,
      'maskLockScreen': maskLockScreen,
    };
  }
}
