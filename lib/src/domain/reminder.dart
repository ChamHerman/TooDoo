T _enumByStorageKey<T>(
  List<T> values,
  String Function(T) storageKeyOf,
  String raw,
  String typeName,
) {
  return values.firstWhere(
    (value) => storageKeyOf(value) == raw,
    orElse: () => throw ArgumentError('Unknown $typeName: $raw'),
  );
}

/// Trigger type of a [Reminder].
enum ReminderKind {
  oneShotDatetime('one_shot_datetime');

  const ReminderKind(this.storageKey);

  final String storageKey;

  static ReminderKind fromStorageKey(String value) =>
      _enumByStorageKey(values, (v) => v.storageKey, value, 'ReminderKind');
}

/// Lifecycle state of a [Reminder] matching GLOSSARY.md.
enum ReminderState {
  scheduled('scheduled'),
  due('due'),
  snoozed('snoozed'),
  completed('completed');

  const ReminderState(this.storageKey);

  final String storageKey;

  static ReminderState fromStorageKey(String value) =>
      _enumByStorageKey(values, (v) => v.storageKey, value, 'ReminderState');
}

/// Delivery intensity when a [Reminder] triggers.
enum AlertMode {
  normal('normal'),
  alarm('alarm');

  const AlertMode(this.storageKey);

  final String storageKey;

  static AlertMode fromStorageKey(String value) =>
      _enumByStorageKey(values, (v) => v.storageKey, value, 'AlertMode');
}

/// Input bundle for creating or editing a one-shot exact-datetime [Reminder].
class OneShotReminderInput {
  const OneShotReminderInput({
    required this.title,
    this.notes,
    required this.triggerAt,
    this.alertMode = AlertMode.normal,
    this.sticky = false,
  });

  final String title;
  final String? notes;
  final DateTime triggerAt;
  final AlertMode alertMode;
  final bool sticky;
}

/// Core domain record representing a user-defined prompt and trigger rule.
class Reminder {
  const Reminder({
    required this.id,
    required this.title,
    this.notes,
    required this.kind,
    required this.state,
    required this.alertMode,
    required this.sticky,
    required this.scheduledAt,
    this.snoozedUntil,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String title;
  final String? notes;
  final ReminderKind kind;
  final ReminderState state;
  final AlertMode alertMode;
  final bool sticky;
  final DateTime scheduledAt;
  final DateTime? snoozedUntil;
  final DateTime createdAt;
  final DateTime updatedAt;

  /// Effective next trigger timestamp accounting for an active snooze.
  DateTime get nextTriggerAt {
    if (state == ReminderState.snoozed && snoozedUntil != null) {
      return snoozedUntil!;
    }
    return scheduledAt;
  }

  /// Returns a copy with specified fields updated.
  Reminder copyWith({
    String? title,
    String? notes,
    bool clearNotes = false,
    ReminderKind? kind,
    ReminderState? state,
    AlertMode? alertMode,
    bool? sticky,
    DateTime? scheduledAt,
    DateTime? snoozedUntil,
    bool clearSnoozedUntil = false,
    DateTime? updatedAt,
  }) {
    return Reminder(
      id: id,
      title: title ?? this.title,
      notes: clearNotes ? null : (notes ?? this.notes),
      kind: kind ?? this.kind,
      state: state ?? this.state,
      alertMode: alertMode ?? this.alertMode,
      sticky: sticky ?? this.sticky,
      scheduledAt: scheduledAt ?? this.scheduledAt,
      snoozedUntil: clearSnoozedUntil
          ? null
          : (snoozedUntil ?? this.snoozedUntil),
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  /// Serializes this [Reminder] into a SQLite row map.
  Map<String, Object?> toSqlMap() {
    return {
      'id': id,
      'title': title,
      'notes': notes,
      'kind': kind.storageKey,
      'state': state.storageKey,
      'alert_mode': alertMode.storageKey,
      'sticky': sticky ? 1 : 0,
      'scheduled_at': scheduledAt.millisecondsSinceEpoch,
      'snoozed_until': snoozedUntil?.millisecondsSinceEpoch,
      'created_at': createdAt.millisecondsSinceEpoch,
      'updated_at': updatedAt.millisecondsSinceEpoch,
    };
  }

  /// Reconstructs a [Reminder] from a SQLite row map.
  factory Reminder.fromSqlMap(Map<String, Object?> map) {
    final snoozedMillis = map['snoozed_until'] as int?;
    return Reminder(
      id: map['id']! as String,
      title: map['title']! as String,
      notes: map['notes'] as String?,
      kind: ReminderKind.fromStorageKey(map['kind']! as String),
      state: ReminderState.fromStorageKey(map['state']! as String),
      alertMode: AlertMode.fromStorageKey(map['alert_mode']! as String),
      sticky: (map['sticky']! as int) == 1,
      scheduledAt: DateTime.fromMillisecondsSinceEpoch(
        map['scheduled_at']! as int,
      ),
      snoozedUntil: snoozedMillis == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(snoozedMillis),
      createdAt: DateTime.fromMillisecondsSinceEpoch(map['created_at']! as int),
      updatedAt: DateTime.fromMillisecondsSinceEpoch(map['updated_at']! as int),
    );
  }
}
