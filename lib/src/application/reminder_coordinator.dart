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
  List<Reminder> get recurringSchedules => _timelineReminders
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
  Future<Reminder> createRecurringSchedule(RecurringScheduleInput input) async {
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
      clearNextOccurrenceAt: true,
      state: nextState,
      clearSnoozedUntil: true,
      timezoneAnchor: input.timezoneAnchor,
      utcOffsetMinutes: _clock.utcOffset.inMinutes,
      clearScheduleRule: true,
      updatedAt: now,
    );

    return _saveUpdatedReminder(updated);
  }

  /// Updates an existing [Countdown] [Reminder] and re-syncs its OS trigger.
  Future<Reminder> updateCountdownReminder({
    required String id,
    required CountdownReminderInput input,
  }) async {
    final existing = await _requireReminder(id);
    final trimmedTitle = _validateTitle(input.title);
    if (input.offset <= Duration.zero) {
      throw ArgumentError('Countdown offset must be positive');
    }
    final normalizedNotes = _normalizeOptionalText(input.notes);
    final now = _clock.now();

    final updated = existing.copyWith(
      title: trimmedTitle,
      notes: normalizedNotes,
      clearNotes: normalizedNotes == null,
      kind: ReminderKind.countdown,
      state: ReminderState.scheduled,
      alertMode: input.alertMode,
      sticky: input.sticky,
      scheduledAt: now.add(input.offset),
      clearNextOccurrenceAt: true,
      clearSnoozedUntil: true,
      timezoneAnchor: TimezoneAnchor.utcInstant,
      utcOffsetMinutes: _clock.utcOffset.inMinutes,
      clearScheduleRule: true,
      updatedAt: now,
    );

    return _saveUpdatedReminder(updated);
  }

  /// Updates an existing [Reminder] as a [Recurring Schedule].
  Future<Reminder> updateRecurringSchedule({
    required String id,
    required RecurringScheduleInput input,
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
      clearNextOccurrenceAt: true,
      state: aligned.isAfter(now) ? ReminderState.scheduled : ReminderState.due,
      clearSnoozedUntil: true,
      timezoneAnchor: input.timezoneAnchor,
      utcOffsetMinutes: _clock.utcOffset.inMinutes,
      scheduleRule: input.rule.copyWith(
        issuedOccurrences: existing.scheduleRule?.issuedOccurrences ?? 0,
      ),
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
        if (await _coalesceDueOrSnoozedRecurring(reminder, now)) {
          changed = true;
        }
        continue;
      }

      if (reminder.state == ReminderState.snoozed) {
        final snoozeElapsed =
            reminder.snoozedUntil != null &&
            !reminder.snoozedUntil!.isAfter(now);
        final coalesced = await _coalesceDueOrSnoozedRecurring(
          reminder,
          now,
          suppressNotification: !snoozeElapsed,
        );
        if (snoozeElapsed) {
          final current = coalesced ? (await _repository.findById(reminder.id))! : reminder;
          await _fireToDue(current, now);
          changed = true;
        } else if (coalesced) {
          changed = true;
        }
        continue;
      }

      if (reminder.scheduledAt.isAfter(now)) {
        continue;
      }

      if (reminder.kind == ReminderKind.recurring &&
          reminder.scheduleRule != null) {
        await _fireInitialRecurringOccurrence(reminder, now);
      } else {
        await _fireToDue(reminder, now);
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
      clearNextOccurrenceAt: true,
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
      final updatedRule =
          reminder.timezoneAnchor == TimezoneAnchor.wallClock &&
              reminder.scheduleRule?.endAt != null
          ? reminder.scheduleRule!.copyWith(
              endAt: reminder.scheduleRule!.endAt!.subtract(delta),
            )
          : reminder.scheduleRule;
      // Preserve relative snoozedUntil duration; adjust only scheduled wall-clock targets.
      final updated = reminder.timezoneAnchor == TimezoneAnchor.wallClock
          ? reminder.copyWith(
              scheduledAt: reminder.scheduledAt.subtract(delta),
              nextOccurrenceAt: reminder.nextOccurrenceAt?.subtract(delta),
              scheduleRule: updatedRule,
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
              updated.nextOccurrenceAt != null)) {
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

  Future<void> _fireToDue(Reminder reminder, DateTime now) async {
    final fired = reminder.copyWith(
      state: ReminderState.due,
      clearSnoozedUntil: true,
      missedCount: reminder.missedCount > 0 ? reminder.missedCount : 1,
      updatedAt: now,
    );
    await _repository.save(fired);
    await _presentDueAlert(fired);
  }

  Future<void> _fireInitialRecurringOccurrence(
    Reminder reminder,
    DateTime now,
  ) async {
    final rule = reminder.scheduleRule!;
    final firedSlot = reminder.scheduledAt;
    final progression = _advanceCoalescedSlots(
      startSlot: firedSlot,
      rule: rule,
      initialMissed: 1,
      initialIssued: rule.issuedOccurrences + 1,
      now: now,
    );

    await _repository.saveOccurrence(
      Occurrence(
        id: generateUuidV4(),
        reminderId: reminder.id,
        scheduledFor: firedSlot,
        firedAt: now,
        missedCount: progression.missedCount,
      ),
    );

    final updatedRule = rule.copyWith(
      issuedOccurrences: progression.issuedCount,
    );
    final fired = reminder.copyWith(
      state: ReminderState.due,
      clearSnoozedUntil: true,
      missedCount: progression.missedCount,
      scheduledAt: firedSlot,
      nextOccurrenceAt: progression.nextFutureSlot,
      clearNextOccurrenceAt: progression.nextFutureSlot == null,
      scheduleRule: updatedRule,
      updatedAt: now,
    );
    await _repository.save(fired);
    await _presentDueAlert(fired);
    if (progression.nextFutureSlot != null) {
      await _schedulePlatformTrigger(fired);
    }
  }

  Future<bool> _coalesceDueOrSnoozedRecurring(
    Reminder reminder,
    DateTime now, {
    bool suppressNotification = false,
  }) async {
    final rule = reminder.scheduleRule;
    final nextSlot = reminder.nextOccurrenceAt;
    if (reminder.kind != ReminderKind.recurring ||
        rule == null ||
        rule.anchorMode != AnchorMode.fixedClock ||
        nextSlot == null ||
        nextSlot.isAfter(now)) {
      return false;
    }

    final progression = _advanceCoalescedSlots(
      startSlot: nextSlot,
      rule: rule,
      initialMissed: reminder.missedCount + 1,
      initialIssued: rule.issuedOccurrences + 1,
      now: now,
    );

    final open = await _repository.findOpenOccurrence(reminder.id);
    if (open != null) {
      await _repository.saveOccurrence(
        open.copyWith(missedCount: progression.missedCount),
      );
    }

    final updatedRule = rule.copyWith(
      issuedOccurrences: progression.issuedCount,
    );
    final coalesced = reminder.copyWith(
      missedCount: progression.missedCount,
      nextOccurrenceAt: progression.nextFutureSlot,
      clearNextOccurrenceAt: progression.nextFutureSlot == null,
      scheduleRule: updatedRule,
      updatedAt: now,
    );
    await _repository.save(coalesced);
    if (!suppressNotification) {
      await _presentDueAlert(coalesced);
    }
    if (progression.nextFutureSlot != null &&
        coalesced.state == ReminderState.due) {
      await _schedulePlatformTrigger(coalesced);
    }
    return true;
  }

  ({int missedCount, int issuedCount, DateTime? nextFutureSlot})
  _advanceCoalescedSlots({
    required DateTime startSlot,
    required ScheduleRule rule,
    required int initialMissed,
    required int initialIssued,
    required DateTime now,
  }) {
    if (rule.anchorMode != AnchorMode.fixedClock) {
      return (
        missedCount: initialMissed,
        issuedCount: initialIssued,
        nextFutureSlot: null,
      );
    }

    var cursor = startSlot;
    var missed = initialMissed;
    var issued = initialIssued;
    DateTime? nextFuture;

    while (true) {
      final candidate = ScheduleCalculator.computeNextTrigger(
        anchorTime: cursor,
        rule: rule,
        totalIssuedCount: issued,
      );
      if (candidate == null) {
        nextFuture = null;
        break;
      }
      if (!candidate.isAfter(now)) {
        missed += 1;
        issued += 1;
        cursor = candidate;
        continue;
      }
      nextFuture = candidate;
      break;
    }

    return (
      missedCount: missed,
      issuedCount: issued,
      nextFutureSlot: nextFuture,
    );
  }

  Future<Reminder> _completeRecurringOccurrence(
    Reminder existing,
    DateTime now,
  ) async {
    final rule = existing.scheduleRule!;
    final open = await _repository.findOpenOccurrence(existing.id);
    var updatedRule = rule;

    if (open != null) {
      await _repository.saveOccurrence(
        open.copyWith(
          resolvedAt: now,
          resolution: OccurrenceResolution.completed,
        ),
      );
    } else {
      updatedRule = rule.copyWith(
        issuedOccurrences: rule.issuedOccurrences + 1,
      );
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

    DateTime? nextTrigger;
    if (updatedRule.anchorMode == AnchorMode.afterCompletion) {
      nextTrigger = ScheduleCalculator.computeNextTrigger(
        anchorTime: now,
        rule: updatedRule,
        totalIssuedCount: updatedRule.issuedOccurrences,
      );
    } else if (existing.state == ReminderState.scheduled) {
      nextTrigger = ScheduleCalculator.computeNextTrigger(
        anchorTime: existing.scheduledAt,
        rule: updatedRule,
        totalIssuedCount: updatedRule.issuedOccurrences,
      );
    } else {
      nextTrigger = existing.nextOccurrenceAt;
    }

    await _clearNotificationsAndAudio(existing.id);
    if (nextTrigger == null) {
      final completed = existing.copyWith(
        state: ReminderState.completed,
        clearSnoozedUntil: true,
        clearNextOccurrenceAt: true,
        missedCount: 0,
        scheduleRule: updatedRule,
        updatedAt: now,
      );
      await _repository.save(completed);
      await _platformBridge.cancelTrigger(existing.id);
      await _reloadTimeline();
      notifyListeners();
      return completed;
    }

    final rescheduled = existing.copyWith(
      state: ReminderState.scheduled,
      clearSnoozedUntil: true,
      clearNextOccurrenceAt: true,
      missedCount: 0,
      scheduledAt: nextTrigger,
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
