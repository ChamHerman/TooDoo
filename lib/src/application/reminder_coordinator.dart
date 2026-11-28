import 'package:flutter/foundation.dart';

import '../data/reminder_repository.dart';
import '../domain/id_generator.dart';
import '../domain/platform_contracts.dart';
import '../domain/quiet_hours.dart';
import '../domain/reminder.dart';
import '../domain/schedule_rule.dart';

/// Top-level application coordinator (Seam 1 entry point) managing Reminder
/// lifecycle transitions, SQLite persistence, Follow-Up Nags, Quiet Hours,
/// and native trigger/notification sync.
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
  QuietHoursConfig _quietHours = const QuietHoursConfig();

  /// Current local timestamp from [Clock].
  DateTime get currentTime => _clock.now();

  /// Current global [QuietHoursConfig].
  QuietHoursConfig get quietHours => _quietHours;

  /// Reminders currently awaiting resolution (`Due`).
  List<Reminder> get dueReminders => _timelineReminders
      .where((r) => r.state == ReminderState.due)
      .toList(growable: false);

  /// Actively ringing or overlapping `Alarm`-mode reminders in `Due`.
  List<Reminder> get activeAlarmQueue => _timelineReminders
      .where(
        (r) =>
            r.state == ReminderState.due &&
            r.alertMode == AlertMode.alarm &&
            r.alarmRinging,
      )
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

  /// Loads persisted reminders & Quiet Hours and fires any elapsed triggers.
  Future<void> initialize() async {
    _quietHours = await _repository.loadQuietHours();
    await _reloadTimeline();
    await fireDueReminders();
    notifyListeners();
  }

  /// Updates global [QuietHoursConfig] and persists it in SQLite.
  Future<void> updateQuietHours(QuietHoursConfig config) async {
    _quietHours = config;
    await _repository.saveQuietHours(config);
    notifyListeners();
  }

  /// Creates and schedules a one-shot exact-datetime [Reminder].
  Future<Reminder> createOneShotReminder(OneShotReminderInput input) async {
    final trimmedTitle = _validateTitle(input.title);
    _validateNagSettings(input.followUpNagMinutes, input.followUpNagMaxCount);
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
      followUpNagMinutes: input.followUpNagMinutes,
      followUpNagMaxCount: input.followUpNagMaxCount,
      createdAt: now,
      updatedAt: now,
    );

    return _persistAndScheduleNew(reminder);
  }

  /// Creates and schedules a relative-offset [Countdown] [Reminder].
  Future<Reminder> createCountdownReminder(CountdownReminderInput input) async {
    final trimmedTitle = _validateTitle(input.title);
    _validateNagSettings(input.followUpNagMinutes, input.followUpNagMaxCount);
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
      followUpNagMinutes: input.followUpNagMinutes,
      followUpNagMaxCount: input.followUpNagMaxCount,
      createdAt: now,
      updatedAt: now,
    );

    return _persistAndScheduleNew(reminder);
  }

  /// Creates and schedules a [Recurring Schedule] [Reminder].
  Future<Reminder> createRecurringSchedule(RecurringScheduleInput input) async {
    final trimmedTitle = _validateTitle(input.title);
    _validateNagSettings(input.followUpNagMinutes, input.followUpNagMaxCount);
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
      followUpNagMinutes: input.followUpNagMinutes,
      followUpNagMaxCount: input.followUpNagMaxCount,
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
    _validateNagSettings(input.followUpNagMinutes, input.followUpNagMaxCount);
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
      followUpNagMinutes: input.followUpNagMinutes,
      clearFollowUpNagMinutes: input.followUpNagMinutes == null,
      followUpNagMaxCount: input.followUpNagMaxCount,
      clearNextNagAt: input.followUpNagMinutes == null || isFuture,
      alarmRinging: nextState == ReminderState.due &&
          input.alertMode == AlertMode.alarm,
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
    _validateNagSettings(input.followUpNagMinutes, input.followUpNagMaxCount);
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
      followUpNagMinutes: input.followUpNagMinutes,
      clearFollowUpNagMinutes: input.followUpNagMinutes == null,
      followUpNagMaxCount: input.followUpNagMaxCount,
      nagsSentCount: 0,
      clearNextNagAt: true,
      alarmRinging: false,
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
    _validateNagSettings(input.followUpNagMinutes, input.followUpNagMaxCount);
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

    final nextState = aligned.isAfter(now)
        ? ReminderState.scheduled
        : ReminderState.due;
    final updated = existing.copyWith(
      title: trimmedTitle,
      notes: normalizedNotes,
      clearNotes: normalizedNotes == null,
      kind: ReminderKind.recurring,
      alertMode: input.alertMode,
      sticky: input.sticky,
      scheduledAt: aligned,
      clearNextOccurrenceAt: true,
      state: nextState,
      clearSnoozedUntil: true,
      timezoneAnchor: input.timezoneAnchor,
      utcOffsetMinutes: _clock.utcOffset.inMinutes,
      followUpNagMinutes: input.followUpNagMinutes,
      clearFollowUpNagMinutes: input.followUpNagMinutes == null,
      followUpNagMaxCount: input.followUpNagMaxCount,
      clearNextNagAt: input.followUpNagMinutes == null ||
          nextState == ReminderState.scheduled,
      alarmRinging: nextState == ReminderState.due &&
          input.alertMode == AlertMode.alarm,
      scheduleRule: input.rule.copyWith(
        issuedOccurrences: existing.scheduleRule?.issuedOccurrences ?? 0,
      ),
      updatedAt: now,
    );

    return _saveUpdatedReminder(updated);
  }

  /// Evaluates scheduled, snoozed, coalescing, and Follow-Up Nag triggers.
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
        final coalesced = await _coalesceDueOrSnoozedRecurring(reminder, now);
        final current = coalesced
            ? (await _repository.findById(reminder.id))!
            : reminder;
        final nagged = await _evaluateFollowUpNag(current, now);
        if (coalesced || nagged) {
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
          final current = coalesced
              ? (await _repository.findById(reminder.id))!
              : reminder;
          await _triggerScheduledOrSnoozed(current, now);
          changed = true;
        } else if (coalesced) {
          changed = true;
        }
        continue;
      }

      if (reminder.scheduledAt.isAfter(now)) {
        continue;
      }

      await _triggerScheduledOrSnoozed(reminder, now);
      changed = true;
    }

    if (changed) {
      await _reloadTimeline();
      notifyListeners();
    }
  }

  /// Silences an actively ringing [Alarm] while preserving its Due/Sticky state.
  Future<void> stopAlarm(String id) async {
    final existing = await _requireReminder(id);
    if (!existing.alarmRinging) {
      return;
    }
    await _platformBridge.stopAlarmAlert(id);
    final updated = existing.copyWith(
      alarmRinging: false,
      updatedAt: _clock.now(),
    );
    await _repository.save(updated);
    await _reloadTimeline();
    notifyListeners();
  }

  /// Defers a [Reminder] by [duration], clearing active Sticky/Alarm alerts
  /// and resetting any pending Follow-Up Nag sequence until re-firing.
  Future<Reminder> snoozeReminder(String id, Duration duration) async {
    if (duration <= Duration.zero) {
      throw ArgumentError('Snooze duration must be positive');
    }
    final existing = await _requireReminder(id);
    final now = _clock.now();
    final snoozed = existing.copyWith(
      state: ReminderState.snoozed,
      snoozedUntil: now.add(duration),
      nagsSentCount: 0,
      clearNextNagAt: true,
      alarmRinging: false,
      updatedAt: now,
    );

    await _repository.save(snoozed);
    await _clearNotificationsAndAudio(id);
    await _schedulePlatformTrigger(snoozed);
    await _reloadTimeline();
    notifyListeners();
    return snoozed;
  }

  /// Marks all currently ringing queued Alarms as Completed.
  Future<void> completeAllActiveAlarms() async {
    final ids = activeAlarmQueue.map((r) => r.id).toList();
    for (final id in ids) {
      await completeReminder(id);
    }
  }

  /// Snoozes all currently ringing queued Alarms by [duration].
  Future<void> snoozeAllActiveAlarms(Duration duration) async {
    final ids = activeAlarmQueue.map((r) => r.id).toList();
    for (final id in ids) {
      await snoozeReminder(id, duration);
    }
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
      nagsSentCount: 0,
      clearNextNagAt: true,
      alarmRinging: false,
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
      await _presentDueAlert(updated, silent: false);
    }
    await _reloadTimeline();
    notifyListeners();
    return updated;
  }

  Future<void> _triggerScheduledOrSnoozed(
    Reminder reminder,
    DateTime now,
  ) async {
    final inQuietHours = _quietHours.isActiveAt(now);

    if (inQuietHours && reminder.alertMode == AlertMode.normal) {
      switch (_quietHours.normalAndNagBehavior) {
        case QuietNormalAndNagBehavior.deferToEnd:
          final wakeAt = _quietHours.nextEndAfter(now);
          final deferred = reminder.state == ReminderState.snoozed
              ? reminder.copyWith(snoozedUntil: wakeAt, updatedAt: now)
              : reminder.copyWith(scheduledAt: wakeAt, updatedAt: now);
          await _repository.save(deferred);
          await _schedulePlatformTrigger(deferred);
          return;
        case QuietNormalAndNagBehavior.skip:
          await _skipQuietOccurrence(reminder, now);
          return;
        case QuietNormalAndNagBehavior.postSilentlyAndPauseNags:
          break;
      }
    }

    final downgradeAlarm =
        inQuietHours &&
        reminder.alertMode == AlertMode.alarm &&
        _quietHours.alarmBehavior == QuietAlarmBehavior.downgradeToSilent;
    final silentDelivery =
        inQuietHours &&
        (downgradeAlarm ||
            (reminder.alertMode == AlertMode.normal &&
                _quietHours.normalAndNagBehavior ==
                    QuietNormalAndNagBehavior.postSilentlyAndPauseNags));

    final initialNextNagAt = _computeInitialNextNagAt(
      reminder: reminder,
      now: now,
      inQuietHours: inQuietHours,
    );

    if (reminder.kind == ReminderKind.recurring &&
        reminder.scheduleRule != null &&
        reminder.state != ReminderState.snoozed) {
      await _fireInitialRecurringOccurrence(
        reminder,
        now,
        silent: silentDelivery,
        alarmRinging: reminder.alertMode == AlertMode.alarm && !downgradeAlarm,
        nextNagAt: initialNextNagAt,
      );
      return;
    }

    final fired = reminder.copyWith(
      state: ReminderState.due,
      clearSnoozedUntil: true,
      missedCount: reminder.missedCount > 0 ? reminder.missedCount : 1,
      nagsSentCount: 0,
      nextNagAt: initialNextNagAt,
      clearNextNagAt: initialNextNagAt == null,
      alarmRinging: reminder.alertMode == AlertMode.alarm && !downgradeAlarm,
      updatedAt: now,
    );
    await _repository.save(fired);
    await _presentDueAlert(fired, silent: silentDelivery);
    if (initialNextNagAt != null) {
      await _scheduleNextNagTrigger(fired, initialNextNagAt);
    }
  }

  DateTime? _computeInitialNextNagAt({
    required Reminder reminder,
    required DateTime now,
    required bool inQuietHours,
  }) {
    final nagMinutes = reminder.followUpNagMinutes;
    if (nagMinutes == null || reminder.followUpNagMaxCount <= 0) {
      return null;
    }
    if (inQuietHours &&
        _quietHours.normalAndNagBehavior != QuietNormalAndNagBehavior.skip) {
      return _quietHours.nextEndAfter(now);
    }
    return now.add(Duration(minutes: nagMinutes));
  }

  Future<void> _skipQuietOccurrence(Reminder reminder, DateTime now) async {
    if (reminder.kind == ReminderKind.recurring &&
        reminder.scheduleRule != null &&
        reminder.state == ReminderState.scheduled) {
      final rule = reminder.scheduleRule!;
      var cursor = reminder.scheduledAt;
      var issued = rule.issuedOccurrences + 1;
      DateTime? nextAwake;

      while (true) {
        final candidate = ScheduleCalculator.computeNextTrigger(
          anchorTime: cursor,
          rule: rule,
          totalIssuedCount: issued,
        );
        if (candidate == null) {
          nextAwake = null;
          break;
        }
        if (_quietHours.isActiveAt(candidate) || !candidate.isAfter(now)) {
          issued += 1;
          cursor = candidate;
          continue;
        }
        nextAwake = candidate;
        break;
      }

      if (nextAwake == null) {
        final completed = reminder.copyWith(
          state: ReminderState.completed,
          clearSnoozedUntil: true,
          clearNextOccurrenceAt: true,
          scheduleRule: rule.copyWith(issuedOccurrences: issued),
          updatedAt: now,
        );
        await _repository.save(completed);
        await _platformBridge.cancelTrigger(reminder.id);
      } else {
        final rescheduled = reminder.copyWith(
          scheduledAt: nextAwake,
          scheduleRule: rule.copyWith(issuedOccurrences: issued),
          updatedAt: now,
        );
        await _repository.save(rescheduled);
        await _schedulePlatformTrigger(rescheduled);
      }
      return;
    }

    final completed = reminder.copyWith(
      state: ReminderState.completed,
      clearSnoozedUntil: true,
      clearNextOccurrenceAt: true,
      updatedAt: now,
    );
    await _repository.save(completed);
    await _platformBridge.cancelTrigger(reminder.id);
  }

  Future<bool> _evaluateFollowUpNag(Reminder reminder, DateTime now) async {
    final nagMinutes = reminder.followUpNagMinutes;
    final nextNag = reminder.nextNagAt;
    if (nagMinutes == null ||
        nextNag == null ||
        nextNag.isAfter(now) ||
        reminder.nagsSentCount >= reminder.followUpNagMaxCount) {
      return false;
    }

    if (_quietHours.isActiveAt(now)) {
      final wakeAt = _quietHours.nextEndAfter(now);
      if (_quietHours.normalAndNagBehavior == QuietNormalAndNagBehavior.skip) {
        var candidate = nextNag.add(Duration(minutes: nagMinutes));
        while (!candidate.isAfter(now) || _quietHours.isActiveAt(candidate)) {
          candidate = candidate.add(Duration(minutes: nagMinutes));
        }
        final updated = reminder.copyWith(nextNagAt: candidate, updatedAt: now);
        await _repository.save(updated);
        await _scheduleNextNagTrigger(updated, candidate);
        return true;
      }
      final paused = reminder.copyWith(nextNagAt: wakeAt, updatedAt: now);
      await _repository.save(paused);
      await _scheduleNextNagTrigger(paused, wakeAt);
      return true;
    }

    await _platformBridge.sendFollowUpNag(
      DueNotificationPayload(
        reminderId: reminder.id,
        title: reminder.title,
        alertMode: AlertMode.normal,
        sticky: reminder.sticky,
        missedCount: reminder.missedCount > 0 ? reminder.missedCount : 1,
        silent: false,
      ),
    );

    final nextSentCount = reminder.nagsSentCount + 1;
    final hasMoreNags = nextSentCount < reminder.followUpNagMaxCount;
    final followingNagAt = hasMoreNags
        ? now.add(Duration(minutes: nagMinutes))
        : null;

    final updated = reminder.copyWith(
      nagsSentCount: nextSentCount,
      nextNagAt: followingNagAt,
      clearNextNagAt: !hasMoreNags,
      updatedAt: now,
    );
    await _repository.save(updated);
    if (followingNagAt != null) {
      await _scheduleNextNagTrigger(updated, followingNagAt);
    }
    return true;
  }

  Future<void> _scheduleNextNagTrigger(
    Reminder reminder,
    DateTime nagTime,
  ) async {
    final nextOcc = reminder.nextOccurrenceAt;
    if (nextOcc != null && !nagTime.isBefore(nextOcc)) {
      return;
    }
    await _platformBridge.scheduleTrigger(
      PlatformTriggerRequest(
        reminderId: reminder.id,
        triggerAt: nagTime,
        alertMode: AlertMode.normal,
        sticky: reminder.sticky,
      ),
    );
  }

  Future<void> _fireInitialRecurringOccurrence(
    Reminder reminder,
    DateTime now, {
    required bool silent,
    required bool alarmRinging,
    DateTime? nextNagAt,
  }) async {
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
      nagsSentCount: 0,
      nextNagAt: nextNagAt,
      clearNextNagAt: nextNagAt == null,
      alarmRinging: alarmRinging,
      scheduleRule: updatedRule,
      updatedAt: now,
    );
    await _repository.save(fired);
    await _presentDueAlert(fired, silent: silent);
    if (progression.nextFutureSlot != null) {
      await _schedulePlatformTrigger(fired);
    } else if (nextNagAt != null) {
      await _scheduleNextNagTrigger(fired, nextNagAt);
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
      final silent =
          _quietHours.isActiveAt(now) &&
          coalesced.alertMode == AlertMode.normal;
      await _presentDueAlert(coalesced, silent: silent);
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
        nagsSentCount: 0,
        clearNextNagAt: true,
        alarmRinging: false,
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
      nagsSentCount: 0,
      clearNextNagAt: true,
      alarmRinging: false,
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

  void _validateNagSettings(int? nagMinutes, int maxCount) {
    if (nagMinutes != null && nagMinutes < 1) {
      throw ArgumentError('Follow-Up Nag interval must be at least 1 minute');
    }
    if (maxCount < 1) {
      throw ArgumentError('Follow-Up Nag max count must be at least 1');
    }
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

  Future<void> _presentDueAlert(
    Reminder reminder, {
    required bool silent,
  }) async {
    final payload = DueNotificationPayload(
      reminderId: reminder.id,
      title: reminder.title,
      alertMode: reminder.alertMode,
      sticky: reminder.sticky,
      missedCount: reminder.missedCount > 0 ? reminder.missedCount : 1,
      silent: silent,
    );
    if (reminder.sticky) {
      await _platformBridge.showStickyNotification(payload);
    } else if (reminder.alertMode == AlertMode.normal || silent) {
      await _platformBridge.showNormalNotification(payload);
    }
    if (reminder.alertMode == AlertMode.alarm && !silent) {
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
