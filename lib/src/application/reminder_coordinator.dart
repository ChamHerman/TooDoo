import 'package:flutter/foundation.dart';

import '../data/reminder_repository.dart';
import '../domain/id_generator.dart';
import '../domain/platform_contracts.dart';
import '../domain/reminder.dart';
import '../domain/schedule_rule.dart';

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

  /// Converts an instant [value] into wall-clock components in the current zone.
  DateTime toWallClock(DateTime value) => _clock.toWallClock(value);

  /// Reminders currently awaiting resolution (`Due`).
  List<Reminder> get dueReminders => _timelineReminders
      .where((r) => r.state == ReminderState.due)
      .toList(growable: false);

  /// Scheduled or snoozed non-recurring reminders waiting for trigger time.
  List<Reminder> get scheduledReminders => _timelineReminders
      .where(
        (r) =>
            (r.state == ReminderState.scheduled ||
                r.state == ReminderState.snoozed) &&
            r.kind != ReminderKind.recurring,
      )
      .toList(growable: false);

  /// Active recurring schedules (`Scheduled`, `Due`, or `Snoozed`).
  List<Reminder> get recurringReminders => _timelineReminders
      .where((r) => r.kind == ReminderKind.recurring)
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
      timezoneAnchor: input.timezoneAnchor,
      utcOffsetMinutes: _clock.utcOffset.inMinutes,
      createdAt: now,
      updatedAt: now,
    );

    return _persistAndScheduleNew(reminder);
  }

  /// Creates and schedules a relative-offset [Countdown] [Reminder].
  Future<Reminder> createCountdownReminder(CountdownReminderInput input) async {
    final trimmedTitle = _validateTitle(input.title);
    if (input.offset <= Duration.zero) {
      throw ArgumentError('Countdown offset must be positive');
    }
    final now = _clock.now();
    final reminder = Reminder(
      id: generateUuidV4(),
      title: trimmedTitle,
      notes: _normalizeOptionalText(input.notes),
      kind: ReminderKind.countdown,
      state: ReminderState.scheduled,
      alertMode: input.alertMode,
      sticky: input.sticky,
      scheduledAt: now.add(input.offset),
      timezoneAnchor: TimezoneAnchor.utcInstant,
      utcOffsetMinutes: _clock.utcOffset.inMinutes,
      createdAt: now,
      updatedAt: now,
    );

    return _persistAndScheduleNew(reminder);
  }

  /// Creates and schedules a [Recurring Schedule] [Reminder].
  Future<Reminder> createRecurringReminder(RecurringReminderInput input) async {
    final trimmedTitle = _validateTitle(input.title);
    ScheduleCalculator.validateRule(input.rule);
    final now = _clock.now();
    final aligned = ScheduleCalculator.alignInitialTrigger(
      input.firstTriggerAt,
      input.rule,
    );
    if (aligned == null || aligned.isBefore(now)) {
      throw ArgumentError('First trigger must fall within rule bounds');
    }

    final reminder = Reminder(
      id: generateUuidV4(),
      title: trimmedTitle,
      notes: _normalizeOptionalText(input.notes),
      kind: ReminderKind.recurring,
      state: ReminderState.scheduled,
      alertMode: input.alertMode,
      sticky: input.sticky,
      scheduledAt: aligned,
      timezoneAnchor: input.timezoneAnchor,
      utcOffsetMinutes: _clock.utcOffset.inMinutes,
      hasNextOccurrence: true,
      scheduleRule: input.rule,
      createdAt: now,
      updatedAt: now,
    );

    return _persistAndScheduleNew(reminder);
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
      kind: ReminderKind.oneShotDatetime,
      alertMode: input.alertMode,
      sticky: input.sticky,
      scheduledAt: input.triggerAt,
      state: nextState,
      clearSnoozedUntil: true,
      timezoneAnchor: input.timezoneAnchor,
      utcOffsetMinutes: _clock.utcOffset.inMinutes,
      clearScheduleRule: true,
      updatedAt: now,
    );

    return _saveUpdatedReminder(updated);
  }

  /// Updates an existing [Reminder] as a [Recurring Schedule].
  Future<Reminder> updateRecurringReminder({
    required String id,
    required RecurringReminderInput input,
  }) async {
    final existing = await _requireReminder(id);
    final trimmedTitle = _validateTitle(input.title);
    ScheduleCalculator.validateRule(input.rule);
    final normalizedNotes = _normalizeOptionalText(input.notes);
    final now = _clock.now();

    final aligned = ScheduleCalculator.alignInitialTrigger(
      input.firstTriggerAt,
      input.rule,
    );
    if (aligned == null ||
        (aligned.isBefore(now) && existing.state != ReminderState.due)) {
      throw ArgumentError('First trigger must fall within rule bounds');
    }

    final updated = existing.copyWith(
      title: trimmedTitle,
      notes: normalizedNotes,
      clearNotes: normalizedNotes == null,
      kind: ReminderKind.recurring,
      alertMode: input.alertMode,
      sticky: input.sticky,
      scheduledAt: aligned,
      state: aligned.isAfter(now) ? ReminderState.scheduled : ReminderState.due,
      clearSnoozedUntil: true,
      timezoneAnchor: input.timezoneAnchor,
      utcOffsetMinutes: _clock.utcOffset.inMinutes,
      scheduleRule: input.rule.copyWith(
        completedOccurrences: existing.scheduleRule?.completedOccurrences ?? 0,
      ),
      hasNextOccurrence: true,
      updatedAt: now,
    );

    return _saveUpdatedReminder(updated);
  }

  /// Evaluates scheduled, snoozed, and coalescing recurring triggers at [Clock.now].
  Future<void> fireDueReminders() async {
    final now = _clock.now();
    final candidates = await _repository.listByStates([
      ReminderState.scheduled,
      ReminderState.snoozed,
      ReminderState.due,
    ]);
    var changed = false;

    for (final reminder in candidates) {
      if (reminder.state == ReminderState.due) {
        if (await _coalesceDueRecurringIfElapsed(reminder, now)) {
          changed = true;
        }
        continue;
      }

      if (reminder.nextTriggerAt.isAfter(now)) {
        continue;
      }

      if (reminder.kind == ReminderKind.recurring &&
          reminder.scheduleRule != null) {
        await _fireRecurringReminder(reminder, now);
      } else {
        await _fireNonRecurringReminder(reminder, now);
      }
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

  /// Marks a [Reminder] or current recurring [Occurrence] as Completed.
  Future<Reminder> completeReminder(String id) async {
    final existing = await _requireReminder(id);
    final now = _clock.now();

    if (existing.kind == ReminderKind.recurring &&
        existing.scheduleRule != null) {
      return _completeRecurringOccurrence(existing, now);
    }

    final completed = existing.copyWith(
      state: ReminderState.completed,
      clearSnoozedUntil: true,
      missedCount: 0,
      updatedAt: now,
    );

    await _repository.save(completed);
    await _platformBridge.cancelTrigger(id);
    await _clearNotificationsAndAudio(id);
    await _reloadTimeline();
    notifyListeners();
    return completed;
  }

  /// Recomputes `wall_clock` triggers when the device timezone offset changes.
  Future<void> handleTimezoneChanged() async {
    final newOffsetMinutes = _clock.utcOffset.inMinutes;
    final active = await _repository.listByStates([
      ReminderState.scheduled,
      ReminderState.snoozed,
      ReminderState.due,
    ]);
    var changed = false;

    for (final reminder in active) {
      if (reminder.utcOffsetMinutes == newOffsetMinutes) {
        continue;
      }
      final delta = Duration(
        minutes: newOffsetMinutes - reminder.utcOffsetMinutes,
      );
      final updated = reminder.timezoneAnchor == TimezoneAnchor.wallClock
          ? reminder.copyWith(
              scheduledAt: reminder.scheduledAt.subtract(delta),
              snoozedUntil: reminder.snoozedUntil?.subtract(delta),
              utcOffsetMinutes: newOffsetMinutes,
              updatedAt: _clock.now(),
            )
          : reminder.copyWith(
              utcOffsetMinutes: newOffsetMinutes,
              updatedAt: _clock.now(),
            );

      await _repository.save(updated);
      if (reminder.timezoneAnchor == TimezoneAnchor.wallClock &&
          (updated.state == ReminderState.scheduled ||
              updated.state == ReminderState.snoozed ||
              (updated.kind == ReminderKind.recurring &&
                  updated.hasNextOccurrence))) {
        await _schedulePlatformTrigger(updated);
      }
      changed = true;
    }

    if (changed) {
      await _reloadTimeline();
      notifyListeners();
    }
  }

  Future<Reminder> _persistAndScheduleNew(Reminder reminder) async {
    await _repository.save(reminder);
    await _schedulePlatformTrigger(reminder);
    await _reloadTimeline();
    notifyListeners();
    return reminder;
  }

  Future<Reminder> _saveUpdatedReminder(Reminder updated) async {
    await _repository.save(updated);
    await _clearNotificationsAndAudio(updated.id);
    if (updated.state == ReminderState.scheduled) {
      await _schedulePlatformTrigger(updated);
    } else {
      await _platformBridge.cancelTrigger(updated.id);
      await _presentDueAlert(updated);
    }
    await _reloadTimeline();
    notifyListeners();
    return updated;
  }

  Future<void> _fireNonRecurringReminder(
    Reminder reminder,
    DateTime now,
  ) async {
    final fired = reminder.copyWith(
      state: ReminderState.due,
      clearSnoozedUntil: true,
      missedCount: reminder.missedCount > 0 ? reminder.missedCount : 1,
      updatedAt: now,
    );
    await _repository.save(fired);
    await _presentDueAlert(fired);
  }

  Future<void> _fireRecurringReminder(
    Reminder reminder,
    DateTime now,
  ) async {
    final rule = reminder.scheduleRule!;
    if (reminder.state == ReminderState.snoozed) {
      final refired = reminder.copyWith(
        state: ReminderState.due,
        clearSnoozedUntil: true,
        missedCount: reminder.missedCount > 0 ? reminder.missedCount : 1,
        updatedAt: now,
      );
      await _repository.save(refired);
      await _presentDueAlert(refired);
      return;
    }

    final firstFiredAt = reminder.scheduledAt;
    var missed = 1;
    DateTime? nextCandidate;
    var hasNext = false;

    if (rule.anchorMode == AnchorMode.fixedClock) {
      var cursor = firstFiredAt;
      var issued = rule.completedOccurrences + missed;
      while (true) {
        final next = ScheduleCalculator.computeNextTrigger(
          anchorTime: cursor,
          rule: rule,
          totalIssuedCount: issued,
        );
        if (next == null) {
          nextCandidate = null;
          hasNext = false;
          break;
        }
        if (!next.isAfter(now)) {
          missed += 1;
          issued += 1;
          cursor = next;
          continue;
        }
        nextCandidate = next;
        hasNext = true;
        break;
      }
    }

    await _repository.saveOccurrence(
      Occurrence(
        id: generateUuidV4(),
        reminderId: reminder.id,
        scheduledFor: firstFiredAt,
        firedAt: now,
        missedCount: missed,
      ),
    );

    final fired = reminder.copyWith(
      state: ReminderState.due,
      clearSnoozedUntil: true,
      missedCount: missed,
      scheduledAt: nextCandidate ?? firstFiredAt,
      hasNextOccurrence: hasNext,
      updatedAt: now,
    );
    await _repository.save(fired);
    await _presentDueAlert(fired);
    if (hasNext && nextCandidate != null) {
      await _schedulePlatformTrigger(fired);
    }
  }

  Future<bool> _coalesceDueRecurringIfElapsed(
    Reminder reminder,
    DateTime now,
  ) async {
    final rule = reminder.scheduleRule;
    if (reminder.kind != ReminderKind.recurring ||
        rule == null ||
        rule.anchorMode != AnchorMode.fixedClock ||
        !reminder.hasNextOccurrence ||
        reminder.scheduledAt.isAfter(now)) {
      return false;
    }

    var cursor = reminder.scheduledAt;
    var missed = reminder.missedCount + 1;
    var issued = rule.completedOccurrences + missed;
    DateTime? nextCandidate;
    var hasNext = false;

    while (true) {
      final next = ScheduleCalculator.computeNextTrigger(
        anchorTime: cursor,
        rule: rule,
        totalIssuedCount: issued,
      );
      if (next == null) {
        nextCandidate = null;
        hasNext = false;
        break;
      }
      if (!next.isAfter(now)) {
        missed += 1;
        issued += 1;
        cursor = next;
        continue;
      }
      nextCandidate = next;
      hasNext = true;
      break;
    }

    final open = await _repository.findOpenOccurrence(reminder.id);
    if (open != null) {
      await _repository.saveOccurrence(open.copyWith(missedCount: missed));
    }

    final coalesced = reminder.copyWith(
      missedCount: missed,
      scheduledAt: nextCandidate ?? cursor,
      hasNextOccurrence: hasNext,
      updatedAt: now,
    );
    await _repository.save(coalesced);
    await _presentDueAlert(coalesced);
    if (hasNext && nextCandidate != null) {
      await _schedulePlatformTrigger(coalesced);
    }
    return true;
  }

  Future<Reminder> _completeRecurringOccurrence(
    Reminder existing,
    DateTime now,
  ) async {
    final rule = existing.scheduleRule!;
    final open = await _repository.findOpenOccurrence(existing.id);
    if (open != null) {
      await _repository.saveOccurrence(
        open.copyWith(
          resolvedAt: now,
          resolution: OccurrenceResolution.completed,
        ),
      );
    } else {
      await _repository.saveOccurrence(
        Occurrence(
          id: generateUuidV4(),
          reminderId: existing.id,
          scheduledFor: existing.scheduledAt,
          firedAt: now,
          resolvedAt: now,
          resolution: OccurrenceResolution.completed,
          missedCount: 1,
        ),
      );
    }

    final newCompletedCount = rule.completedOccurrences + 1;
    final updatedRule = rule.copyWith(completedOccurrences: newCompletedCount);

    DateTime? nextTrigger;
    if (rule.anchorMode == AnchorMode.afterCompletion) {
      nextTrigger = ScheduleCalculator.computeNextTrigger(
        anchorTime: now,
        rule: updatedRule,
        totalIssuedCount: newCompletedCount,
      );
    } else if (existing.state == ReminderState.scheduled ||
        existing.state == ReminderState.snoozed) {
      nextTrigger = ScheduleCalculator.computeNextTrigger(
        anchorTime: existing.scheduledAt,
        rule: updatedRule,
        totalIssuedCount: newCompletedCount,
      );
    } else if (existing.hasNextOccurrence &&
        (rule.maxOccurrences == null ||
            newCompletedCount < rule.maxOccurrences!)) {
      nextTrigger = existing.scheduledAt;
    }

    await _clearNotificationsAndAudio(existing.id);
    if (nextTrigger == null) {
      final finished = existing.copyWith(
        state: ReminderState.completed,
        clearSnoozedUntil: true,
        missedCount: 0,
        hasNextOccurrence: false,
        scheduleRule: updatedRule,
        updatedAt: now,
      );
      await _repository.save(finished);
      await _platformBridge.cancelTrigger(existing.id);
      await _reloadTimeline();
      notifyListeners();
      return finished;
    }

    final rescheduled = existing.copyWith(
      state: ReminderState.scheduled,
      clearSnoozedUntil: true,
      missedCount: 0,
      scheduledAt: nextTrigger,
      hasNextOccurrence: true,
      scheduleRule: updatedRule,
      updatedAt: now,
    );
    await _repository.save(rescheduled);
    await _schedulePlatformTrigger(rescheduled);
    await _reloadTimeline();
    notifyListeners();
    return rescheduled;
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
      missedCount: reminder.missedCount > 0 ? reminder.missedCount : 1,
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
