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
  }) : this._internal(repository, clock, platformBridge);

  ReminderCoordinator._internal(
    this._repository,
    this._clock,
    this._platformBridge,
  );

  final SqliteReminderRepository _repository;
  final Clock _clock;
  final PlatformBridge _platformBridge;

  List<Reminder> _timelineReminders = const [];

  /// Current local timestamp from [Clock].
  DateTime get currentTime => _clock.now();

  /// Reminders currently awaiting resolution (`Due`).
  List<Reminder> get dueReminders => _timelineReminders
      .where((r) => r.state == ReminderState.due)
      .toList(growable: false);

  /// Scheduled or snoozed reminders waiting for their next trigger time.
  List<Reminder> get scheduledReminders => _timelineReminders
      .where(
        (r) =>
            r.state == ReminderState.scheduled ||
            r.state == ReminderState.snoozed,
      )
      .toList(growable: false);

  /// Loads persisted reminders from SQLite and fires any already elapsed ones.
  Future<void> initialize() async {
    await _reloadTimeline();
    await fireDueReminders();
    notifyListeners();
  }

  /// Creates and schedules a one-shot exact-datetime [Reminder].
  Future<Reminder> createOneShotReminder(OneShotReminderInput input) async {
    final trimmedTitle = _validateTitle(input.title);
    final now = _clock.now();
    if (!input.triggerAt.isAfter(now)) {
      throw ArgumentError('Reminder trigger time must be in the future');
    }

    final reminder = Reminder(
      id: generateUuidV4(),
      title: trimmedTitle,
      notes: _normalizeOptionalText(input.notes),
      kind: ReminderKind.oneShotDatetime,
      state: ReminderState.scheduled,
      alertMode: input.alertMode,
      sticky: input.sticky,
      scheduledAt: input.triggerAt,
      createdAt: now,
      updatedAt: now,
    );

    await _repository.save(reminder);
    await _schedulePlatformTrigger(reminder);
    await _reloadTimeline();
    notifyListeners();
    return reminder;
  }

  /// Updates an existing one-shot [Reminder] and re-syncs OS triggers/alerts.
  Future<Reminder> updateOneShotReminder({
    required String id,
    required OneShotReminderInput input,
  }) async {
    final existing = await _requireReminder(id);
    final trimmedTitle = _validateTitle(input.title);
    final normalizedNotes = _normalizeOptionalText(input.notes);
    final now = _clock.now();

    final isFuture = input.triggerAt.isAfter(now);
    if (!isFuture && existing.state != ReminderState.due) {
      throw ArgumentError('Reminder trigger time must be in the future');
    }

    final nextState = isFuture ? ReminderState.scheduled : ReminderState.due;
    final updated = existing.copyWith(
      title: trimmedTitle,
      notes: normalizedNotes,
      clearNotes: normalizedNotes == null,
      alertMode: input.alertMode,
      sticky: input.sticky,
      scheduledAt: input.triggerAt,
      state: nextState,
      clearSnoozedUntil: true,
      updatedAt: now,
    );

    await _repository.save(updated);
    await _clearNotificationsAndAudio(id);
    if (updated.state == ReminderState.scheduled) {
      await _schedulePlatformTrigger(updated);
    } else {
      await _platformBridge.cancelTrigger(id);
      await _presentDueAlert(updated);
    }
    await _reloadTimeline();
    notifyListeners();
    return updated;
  }

  /// Evaluates scheduled/snoozed reminders against [Clock.now] and fires due ones.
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
      await _reloadTimeline();
      notifyListeners();
    }
  }

  /// Defers a [Reminder] by [duration], clearing active Sticky/Alarm alerts
  /// while preserving its original [AlertMode] and [sticky] flag for re-firing.
  Future<Reminder> snoozeReminder(String id, Duration duration) async {
    if (duration <= Duration.zero) {
      throw ArgumentError('Snooze duration must be positive');
    }
    final existing = await _requireReminder(id);
    final now = _clock.now();
    final snoozed = existing.copyWith(
      state: ReminderState.snoozed,
      snoozedUntil: now.add(duration),
      updatedAt: now,
    );

    await _repository.save(snoozed);
    await _clearNotificationsAndAudio(id);
    await _schedulePlatformTrigger(snoozed);
    await _reloadTimeline();
    notifyListeners();
    return snoozed;
  }

  /// Marks a [Reminder] as Completed, canceling its OS trigger and Sticky alert.
  Future<Reminder> completeReminder(String id) async {
    final existing = await _requireReminder(id);
    final now = _clock.now();
    final completed = existing.copyWith(
      state: ReminderState.completed,
      clearSnoozedUntil: true,
      updatedAt: now,
    );

    await _repository.save(completed);
    await _platformBridge.cancelTrigger(id);
    await _clearNotificationsAndAudio(id);
    await _reloadTimeline();
    notifyListeners();
    return completed;
  }

  Future<Reminder> _requireReminder(String id) async {
    final existing = await _repository.findById(id);
    if (existing == null) {
      throw StateError('Reminder $id not found');
    }
    return existing;
  }

  String _validateTitle(String title) {
    final trimmed = title.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError('Reminder title must not be empty');
    }
    return trimmed;
  }

  Future<void> _reloadTimeline() async {
    _timelineReminders = await _repository.listByStates([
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
    final payload = DueNotificationPayload(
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
