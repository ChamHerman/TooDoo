import 'package:flutter/foundation.dart';

import '../data/reminder_repository.dart';
import '../domain/id_generator.dart';
import '../domain/platform_contracts.dart';
import '../domain/reminder.dart';

/// Top-level application coordinator (Seam 1 entry point) managing Reminder
/// lifecycle transitions, SQLite persistence, and native trigger/notification sync.
class ReminderCoordinator extends ChangeNotifier {
  ReminderCoordinator({
    required SqliteReminderRepository repository,
    required Clock clock,
    required PlatformBridge platformBridge,
    required SecureStorage secureStorage,
  }) : this._internal(
          repository,
          clock,
          platformBridge,
          secureStorage,
        );

  ReminderCoordinator._internal(
    this._repository,
    this._clock,
    this._platformBridge,
    this._secureStorage,
  );

  final SqliteReminderRepository _repository;
  final Clock _clock;
  final PlatformBridge _platformBridge;
  final SecureStorage _secureStorage;

  List<Reminder> _activeReminders = const [];

  /// Read-only clock exposed for UI countdown formatting.
  Clock get clock => _clock;

  /// Secure storage reference exposed to settings/assistant layers.
  SecureStorage get secureStorage => _secureStorage;

  /// Reminders currently awaiting resolution (`Due`).
  List<Reminder> get dueReminders => _activeReminders
      .where((r) => r.state == ReminderState.due)
      .toList(growable: false);

  /// Upcoming active reminders (`Scheduled` or `Snoozed`).
  List<Reminder> get scheduledReminders => _activeReminders
      .where(
        (r) =>
            r.state == ReminderState.scheduled ||
            r.state == ReminderState.snoozed,
      )
      .toList(growable: false);

  /// Loads persisted active reminders from SQLite.
  Future<void> initialize() async {
    await _reloadActive();
    notifyListeners();
  }

  /// Creates and schedules a one-shot exact-datetime [Reminder].
  Future<Reminder> createOneShotReminder({
    required String title,
    String? notes,
    required DateTime triggerAt,
    AlertMode alertMode = AlertMode.normal,
    bool sticky = false,
  }) async {
    final trimmedTitle = title.trim();
    if (trimmedTitle.isEmpty) {
      throw ArgumentError('Reminder title must not be empty');
    }
    final normalizedNotes = _normalizeOptionalText(notes);
    final now = _clock.now();
    final reminder = Reminder(
      id: generateUuidV4(),
      title: trimmedTitle,
      notes: normalizedNotes,
      kind: ReminderKind.oneShotDatetime,
      state: ReminderState.scheduled,
      alertMode: alertMode,
      sticky: sticky,
      scheduledAt: triggerAt,
      createdAt: now,
      updatedAt: now,
    );

    await _repository.save(reminder);
    await _schedulePlatformTrigger(reminder);
    await _reloadActive();
    notifyListeners();
    return reminder;
  }

  /// Updates an existing one-shot [Reminder] and re-syncs OS triggers/notifications.
  Future<Reminder> updateOneShotReminder({
    required String id,
    required String title,
    String? notes,
    required DateTime triggerAt,
    required AlertMode alertMode,
    required bool sticky,
  }) async {
    final existing = await _repository.findById(id);
    if (existing == null) {
      throw StateError('Reminder $id not found');
    }
    final trimmedTitle = title.trim();
    if (trimmedTitle.isEmpty) {
      throw ArgumentError('Reminder title must not be empty');
    }
    final now = _clock.now();
    final isFuture = triggerAt.isAfter(now);
    final nextState = isFuture ? ReminderState.scheduled : existing.state;
    final updated = existing.copyWith(
      title: trimmedTitle,
      notes: _normalizeOptionalText(notes),
      clearNotes: _normalizeOptionalText(notes) == null,
      alertMode: alertMode,
      sticky: sticky,
      scheduledAt: triggerAt,
      state: nextState,
      clearSnoozedUntil: isFuture,
      updatedAt: now,
    );

    await _repository.save(updated);
    if (updated.state == ReminderState.scheduled) {
      await _clearNotificationsAndAudio(id);
      await _schedulePlatformTrigger(updated);
    } else if (updated.state == ReminderState.due) {
      await _presentDueAlert(updated);
    }
    await _reloadActive();
    notifyListeners();
    return updated;
  }

  /// Evaluates all scheduled/snoozed reminders against [Clock.now] and fires due ones.
  Future<void> fireDueReminders() async {
    final now = _clock.now();
    final candidates = await _repository.listByStates([
      ReminderState.scheduled,
      ReminderState.snoozed,
    ]);
    var changed = false;

    for (final reminder in candidates) {
      if (reminder.nextTriggerAt.isAfter(now)) {
        continue;
      }
      final fired = reminder.copyWith(
        state: ReminderState.due,
        clearSnoozedUntil: true,
        updatedAt: now,
      );
      await _repository.save(fired);
      await _presentDueAlert(fired);
      changed = true;
    }

    if (changed) {
      await _reloadActive();
      notifyListeners();
    }
  }

  /// Defers a [Reminder] by [duration], clearing active Sticky/Alarm alerts
  /// while preserving its original [AlertMode] and [sticky] flag for re-firing.
  Future<Reminder> snoozeReminder(String id, Duration duration) async {
    if (duration <= Duration.zero) {
      throw ArgumentError('Snooze duration must be positive');
    }
    final existing = await _repository.findById(id);
    if (existing == null) {
      throw StateError('Reminder $id not found');
    }
    final now = _clock.now();
    final snoozedUntil = now.add(duration);
    final snoozed = existing.copyWith(
      state: ReminderState.snoozed,
      snoozedUntil: snoozedUntil,
      updatedAt: now,
    );

    await _repository.save(snoozed);
    await _clearNotificationsAndAudio(id);
    await _schedulePlatformTrigger(snoozed);
    await _reloadActive();
    notifyListeners();
    return snoozed;
  }

  /// Resolves a [Reminder] as Completed ("Done"), canceling triggers and Sticky alerts.
  Future<Reminder> completeReminder(String id) async {
    final existing = await _repository.findById(id);
    if (existing == null) {
      throw StateError('Reminder $id not found');
    }
    final now = _clock.now();
    final completed = existing.copyWith(
      state: ReminderState.completed,
      clearSnoozedUntil: true,
      updatedAt: now,
    );

    await _repository.save(completed);
    await _platformBridge.cancelTrigger(id);
    await _clearNotificationsAndAudio(id);
    await _reloadActive();
    notifyListeners();
    return completed;
  }

  Future<void> _reloadActive() async {
    _activeReminders = await _repository.listByStates([
      ReminderState.due,
      ReminderState.scheduled,
      ReminderState.snoozed,
    ]);
  }

  Future<void> _schedulePlatformTrigger(Reminder reminder) {
    return _platformBridge.scheduleTrigger(
      PlatformTriggerRequest(
        reminderId: reminder.id,
        triggerAt: reminder.nextTriggerAt,
        alertMode: reminder.alertMode,
        sticky: reminder.sticky,
      ),
    );
  }

  Future<void> _presentDueAlert(Reminder reminder) async {
    final payload = StickyNotificationPayload(
      reminderId: reminder.id,
      title: reminder.title,
      alertMode: reminder.alertMode,
      sticky: reminder.sticky,
    );
    if (reminder.sticky) {
      await _platformBridge.showStickyNotification(payload);
    } else if (reminder.alertMode == AlertMode.normal) {
      await _platformBridge.showNormalNotification(payload);
    }
    if (reminder.alertMode == AlertMode.alarm) {
      await _platformBridge.startAlarmAlert(payload);
    }
  }

  Future<void> _clearNotificationsAndAudio(String reminderId) async {
    await _platformBridge.stopAlarmAlert(reminderId);
    await _platformBridge.cancelNotification(reminderId);
  }

  String? _normalizeOptionalText(String? input) {
    final trimmed = input?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      return null;
    }
    return trimmed;
  }
}
