import 'package:flutter/material.dart';

import '../application/reminder_coordinator.dart';
import '../domain/assistant_models.dart';
import '../domain/reminder.dart';
import '../domain/schedule_rule.dart';
import 'recurring_rule_fields.dart';
import 'retro_controls.dart';
import 'time_formatting.dart';
import 'toodoo_theme.dart';

/// Result returned when closing [QuickCreateSheet].
enum QuickSheetResult { saved, archived, deleted }

/// Bottom sheet for creating or editing Datetime, Countdown, or Recurring items.
class QuickCreateSheet extends StatefulWidget {
  const QuickCreateSheet({
    super.key,
    required this.coordinator,
    this.existing,
    this.initialDraft,
  });

  final ReminderCoordinator coordinator;
  final Reminder? existing;
  final AssistantReminderDraft? initialDraft;

  @override
  State<QuickCreateSheet> createState() => _QuickCreateSheetState();
}

class _QuickCreateSheetState extends State<QuickCreateSheet> {
  late final TextEditingController _titleController;
  late final TextEditingController _notesController;
  late final TextEditingController _countdownValueController;
  late final TextEditingController _intervalValueController;
  late final TextEditingController _maxOccurrencesController;
  late final TextEditingController _nagMinutesController;
  late final TextEditingController _nagMaxController;
  late final RecurringFormDraft _recurringDraft;

  late ReminderKind _kind;
  late DateTime _selectedDateTime;
  late AlertMode _alertMode;
  late bool _sticky;
  bool _stickyEditedManually = false;
  late bool _nagEnabled;
  bool _countdownUsesHours = false;

  String? _validationError;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final existing = widget.existing;
    final draft = widget.initialDraft;
    final now = widget.coordinator.currentTime;
    final draftRule = draft?.scheduleRule;
    _recurringDraft = draft != null && draftRule != null
        ? RecurringFormDraft(
            intervalText: draftRule.intervalValue.toString(),
            intervalUnit: draftRule.intervalUnit,
            anchorMode: draftRule.anchorMode,
            weekdaysMask: draftRule.weekdaysMask ?? WeekdayMask.all,
            activeHoursEnabled: draftRule.hasActiveHours,
            activeStartMinutes: draftRule.activeHoursStartMinutes ?? (8 * 60),
            activeEndMinutes: draftRule.activeHoursEndMinutes ?? (22 * 60),
            timezoneAnchor: draft.timezoneAnchor,
            maxOccurrencesText: draftRule.maxOccurrences?.toString() ?? '',
            endAt: draftRule.endAt,
          )
        : RecurringFormDraft.fromExisting(existing);

    _titleController = TextEditingController(
      text: draft?.title ?? existing?.title ?? '',
    );
    _notesController = TextEditingController(text: existing?.notes ?? '');
    _intervalValueController = TextEditingController(
      text: _recurringDraft.intervalText,
    );
    _maxOccurrencesController = TextEditingController(
      text: _recurringDraft.maxOccurrencesText,
    );
    final nag = draft?.followUpNag ?? existing?.followUpNag;
    _nagEnabled = nag != null;
    _nagMinutesController = TextEditingController(
      text: (nag?.intervalMinutes ?? 15).toString(),
    );
    final prefs = widget.coordinator.preferences;
    _nagMaxController = TextEditingController(
      text: (nag?.maxCount ?? prefs.defaultFollowUpNagMaxCount).toString(),
    );

    _kind = draft?.kind ?? existing?.kind ?? ReminderKind.oneShotDatetime;
    final defaultTime = now.add(const Duration(hours: 1));
    _selectedDateTime =
        draft?.triggerAt ??
        existing?.nextTriggerAt ??
        DateTime(
          defaultTime.year,
          defaultTime.month,
          defaultTime.day,
          defaultTime.hour,
          defaultTime.minute,
        );

    final parts = (draft != null && draft.countdownOffset != null)
        ? draft.countdownDisplayParts()
        : (() {
            final remainingMinutes = existing?.kind == ReminderKind.countdown
                ? existing!.scheduledAt
                      .difference(now)
                      .inMinutes
                      .clamp(1, 10080)
                : 15;
            final usesHours =
                existing?.kind == ReminderKind.countdown &&
                remainingMinutes >= 60 &&
                remainingMinutes % 60 == 0;
            return (
              value: usesHours ? remainingMinutes ~/ 60 : remainingMinutes,
              usesHours: usesHours,
            );
          })();
    _countdownUsesHours = parts.usesHours;
    _countdownValueController = TextEditingController(
      text: parts.value.toString(),
    );

    _alertMode =
        draft?.alertMode ?? existing?.alertMode ?? prefs.defaultAlertMode;
    _sticky =
        draft?.sticky ?? existing?.sticky ?? prefs.defaultStickyFor(_alertMode);
    _stickyEditedManually = draft?.hasExplicitSticky ?? false;
  }

  void _selectAlertMode(AlertMode mode) {
    setState(() {
      _alertMode = mode;
      if (widget.existing == null && !_stickyEditedManually) {
        _sticky = widget.coordinator.preferences.defaultStickyFor(mode);
      }
    });
  }

  @override
  void dispose() {
    _titleController.dispose();
    _notesController.dispose();
    _countdownValueController.dispose();
    _intervalValueController.dispose();
    _maxOccurrencesController.dispose();
    _nagMinutesController.dispose();
    _nagMaxController.dispose();
    super.dispose();
  }

  Future<void> _pickDate() async {
    final now = widget.coordinator.currentTime;
    final earliest = _selectedDateTime.isBefore(now) ? _selectedDateTime : now;
    final picked = await showDatePicker(
      context: context,
      initialDate: _selectedDateTime,
      firstDate: DateTime(earliest.year, earliest.month, earliest.day),
      lastDate: DateTime(now.year + 10),
    );
    if (picked == null || !mounted) {
      return;
    }
    setState(() {
      _selectedDateTime = DateTime(
        picked.year,
        picked.month,
        picked.day,
        _selectedDateTime.hour,
        _selectedDateTime.minute,
      );
      _validationError = null;
    });
  }

  Future<void> _pickTime() async {
    final currentMinutes =
        (_selectedDateTime.hour * 60) + _selectedDateTime.minute;
    final minutes = await pickMinutesOfDay(context, currentMinutes);
    if (minutes == null || !mounted) {
      return;
    }
    setState(() {
      _selectedDateTime = DateTime(
        _selectedDateTime.year,
        _selectedDateTime.month,
        _selectedDateTime.day,
        minutes ~/ 60,
        minutes % 60,
      );
      _validationError = null;
    });
  }

  Future<void> _pickActiveMinutes(bool isStart) async {
    final current = isStart
        ? _recurringDraft.activeStartMinutes
        : _recurringDraft.activeEndMinutes;
    final minutes = await pickMinutesOfDay(context, current);
    if (minutes == null || !mounted) {
      return;
    }
    setState(() {
      if (isStart) {
        _recurringDraft.activeStartMinutes = minutes;
      } else {
        _recurringDraft.activeEndMinutes = minutes;
      }
    });
  }

  Future<void> _pickEndAt() async {
    final now = widget.coordinator.currentTime;
    final picked = await showDatePicker(
      context: context,
      initialDate: _recurringDraft.endAt ?? _selectedDateTime,
      firstDate: DateTime(now.year, now.month, now.day),
      lastDate: DateTime(now.year + 10),
    );
    if (picked == null || !mounted) {
      return;
    }
    setState(() {
      _recurringDraft.endAt = DateTime(
        picked.year,
        picked.month,
        picked.day,
        23,
        59,
      );
    });
  }

  void _applyCountdownPreset(int minutes) {
    setState(() {
      _countdownUsesHours = false;
      _countdownValueController.text = minutes.toString();
      _selectedDateTime = widget.coordinator.currentTime.add(
        Duration(minutes: minutes),
      );
      _validationError = null;
    });
  }

  void _syncCountdownPreview() {
    final parsed = int.tryParse(_countdownValueController.text.trim());
    if (parsed != null && parsed > 0) {
      final offset = _countdownUsesHours
          ? Duration(hours: parsed)
          : Duration(minutes: parsed);
      _selectedDateTime = widget.coordinator.currentTime.add(offset);
    }
  }

  Future<void> _save() async {
    final title = _titleController.text.trim();
    if (title.isEmpty) {
      setState(() => _validationError = 'Enter a reminder title');
      return;
    }

    try {
      setState(() => _validationError = null);
      switch (_kind) {
        case ReminderKind.countdown:
          await _saveCountdown(title);
        case ReminderKind.recurring:
          await _saveRecurring(title);
        case ReminderKind.oneShotDatetime:
          await _saveOneShot(title);
      }
      if (mounted) {
        Navigator.of(context).pop(QuickSheetResult.saved);
      }
    } on ArgumentError catch (err) {
      if (mounted) {
        setState(() {
          _saving = false;
          _validationError = err.message?.toString() ?? 'Invalid input';
        });
      }
    }
  }

  FollowUpNagConfig? _parseNagConfig() {
    if (!_nagEnabled) {
      return null;
    }
    final minutes = int.tryParse(_nagMinutesController.text.trim()) ?? 0;
    final maxCount = int.tryParse(_nagMaxController.text.trim()) ?? 0;
    final config = FollowUpNagConfig(
      intervalMinutes: minutes,
      maxCount: maxCount,
    );
    config.validate();
    return config;
  }

  Future<void> _saveCountdown(String title) async {
    final nag = _parseNagConfig();
    final raw = int.tryParse(_countdownValueController.text.trim());
    if (raw == null || raw < 1) {
      throw ArgumentError(
        _countdownUsesHours
            ? 'Enter at least 1 hour'
            : 'Enter at least 1 minute',
      );
    }
    final offset = _countdownUsesHours
        ? Duration(hours: raw)
        : Duration(minutes: raw);
    setState(() => _saving = true);
    final input = CountdownReminderInput(
      title: title,
      notes: _notesController.text,
      offset: offset,
      alertMode: _alertMode,
      sticky: _sticky,
      followUpNag: nag,
    );
    final existing = widget.existing;
    if (existing == null) {
      await widget.coordinator.createCountdownReminder(input);
    } else {
      await widget.coordinator.updateCountdownReminder(
        id: existing.id,
        input: input,
      );
    }
  }

  Future<void> _saveRecurring(String title) async {
    final nag = _parseNagConfig();
    final rule = _recurringDraft.buildValidatedRule();
    final now = widget.coordinator.currentTime;
    final existing = widget.existing;
    final firstTrigger = existing == null && !_selectedDateTime.isAfter(now)
        ? ScheduleCalculator.computeNextTrigger(
                anchorTime: now,
                rule: rule,
                totalIssuedCount: 0,
              ) ??
              now
        : _selectedDateTime;

    setState(() => _saving = true);
    final input = RecurringScheduleInput(
      title: title,
      notes: _notesController.text,
      firstTriggerAt: firstTrigger,
      rule: rule,
      alertMode: _alertMode,
      sticky: _sticky,
      followUpNag: nag,
      timezoneAnchor: _recurringDraft.timezoneAnchor,
    );
    if (existing == null) {
      await widget.coordinator.createRecurringSchedule(input);
    } else {
      await widget.coordinator.updateRecurringSchedule(
        id: existing.id,
        input: input,
      );
    }
  }

  Future<void> _saveOneShot(String title) async {
    final nag = _parseNagConfig();
    final now = widget.coordinator.currentTime;
    final existing = widget.existing;
    final allowsPastDue = existing?.state == ReminderState.due;
    if (!allowsPastDue && !_selectedDateTime.isAfter(now)) {
      throw ArgumentError('Choose a future date and time');
    }
    setState(() => _saving = true);
    final input = OneShotReminderInput(
      title: title,
      notes: _notesController.text,
      triggerAt: _selectedDateTime,
      alertMode: _alertMode,
      sticky: _sticky,
      followUpNag: nag,
      timezoneAnchor: _recurringDraft.timezoneAnchor,
    );
    if (existing == null) {
      await widget.coordinator.createOneShotReminder(input);
    } else {
      await widget.coordinator.updateOneShotReminder(
        id: existing.id,
        input: input,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final bottomInset = media.viewInsets.bottom;
    final maxHeight = media.size.height * 0.92;
    final accent = Theme.of(context).colorScheme.primary;
    final isEditing = widget.existing != null;

    return Container(
      constraints: BoxConstraints(maxHeight: maxHeight),
      decoration: const BoxDecoration(
        color: TooDooColors.surface,
        border: Border(top: BorderSide(color: TooDooColors.border)),
        borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
      ),
      padding: EdgeInsets.fromLTRB(16, 16, 16, 16 + bottomInset),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                isEditing ? 'EDIT REMINDER' : 'NEW REMINDER',
                style: TooDooTheme.monoNumeric.copyWith(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 1.2,
                  color: accent,
                ),
              ),
              Text(
                key: const Key('quick_create_timestamp_label'),
                formatDateTimeStamp(_selectedDateTime),
                style: TooDooTheme.monoNumeric.copyWith(
                  fontSize: 12,
                  color: TooDooColors.textMuted,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Flexible(
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!isEditing)
                    Row(
                      children: [
                        Expanded(
                          child: RetroTogglePill(
                            key: const Key('kind_datetime_tab'),
                            label: 'Datetime',
                            selected: _kind == ReminderKind.oneShotDatetime,
                            activeColor: accent,
                            onTap: () => setState(
                              () => _kind = ReminderKind.oneShotDatetime,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: RetroTogglePill(
                            key: const Key('kind_countdown_tab'),
                            label: 'Countdown',
                            selected: _kind == ReminderKind.countdown,
                            activeColor: accent,
                            onTap: () {
                              setState(() => _kind = ReminderKind.countdown);
                              _syncCountdownPreview();
                            },
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: RetroTogglePill(
                            key: const Key('kind_recurring_tab'),
                            label: 'Recurring',
                            selected: _kind == ReminderKind.recurring,
                            activeColor: accent,
                            onTap: () => setState(() {
                              _kind = ReminderKind.recurring;
                              _selectedDateTime =
                                  widget.coordinator.currentTime;
                            }),
                          ),
                        ),
                      ],
                    ),
                  const SizedBox(height: 12),
                  TextField(
                    key: const Key('quick_create_title_field'),
                    controller: _titleController,
                    autofocus: !isEditing,
                    decoration: const InputDecoration(
                      labelText: 'Reminder',
                      hintText: 'e.g., pay tarumt fees',
                    ),
                  ),
                  if (_validationError != null) ...[
                    const SizedBox(height: 6),
                    Text(
                      _validationError!,
                      style: const TextStyle(
                        color: TooDooColors.urgencyCoral,
                        fontSize: 12,
                      ),
                    ),
                  ],
                  const SizedBox(height: 10),
                  TextField(
                    key: const Key('quick_create_notes_field'),
                    controller: _notesController,
                    decoration: const InputDecoration(
                      labelText: 'Notes (optional)',
                    ),
                  ),
                  const SizedBox(height: 12),
                  if (_kind == ReminderKind.countdown) ...[
                    Wrap(
                      spacing: 8,
                      children: [
                        ActionChip(
                          key: const Key('countdown_chip_15m'),
                          label: const Text('15m'),
                          onPressed: () => _applyCountdownPreset(15),
                        ),
                        ActionChip(
                          key: const Key('countdown_chip_30m'),
                          label: const Text('30m'),
                          onPressed: () => _applyCountdownPreset(30),
                        ),
                        ActionChip(
                          key: const Key('countdown_chip_1h'),
                          label: const Text('1h'),
                          onPressed: () => _applyCountdownPreset(60),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            key: const Key('countdown_custom_minutes_field'),
                            controller: _countdownValueController,
                            keyboardType: TextInputType.number,
                            onChanged: (_) => setState(_syncCountdownPreview),
                            decoration: InputDecoration(
                              labelText: _countdownUsesHours
                                  ? 'Hours from now'
                                  : 'Minutes from now',
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        RetroTogglePill(
                          key: const Key('countdown_unit_min'),
                          label: 'M',
                          selected: !_countdownUsesHours,
                          activeColor: accent,
                          onTap: () => setState(() {
                            _countdownUsesHours = false;
                            _syncCountdownPreview();
                          }),
                        ),
                        const SizedBox(width: 6),
                        RetroTogglePill(
                          key: const Key('countdown_unit_hr'),
                          label: 'H',
                          selected: _countdownUsesHours,
                          activeColor: accent,
                          onTap: () => setState(() {
                            _countdownUsesHours = true;
                            _syncCountdownPreview();
                          }),
                        ),
                      ],
                    ),
                  ] else ...[
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton.icon(
                            key: const Key('pick_date_button'),
                            onPressed: _pickDate,
                            style: OutlinedButton.styleFrom(
                              side: const BorderSide(
                                color: TooDooColors.border,
                              ),
                              foregroundColor: TooDooColors.textPrimary,
                            ),
                            icon: const Icon(Icons.calendar_today, size: 16),
                            label: const Text('Pick Date'),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: OutlinedButton.icon(
                            key: const Key('pick_time_button'),
                            onPressed: _pickTime,
                            style: OutlinedButton.styleFrom(
                              side: const BorderSide(
                                color: TooDooColors.border,
                              ),
                              foregroundColor: TooDooColors.textPrimary,
                            ),
                            icon: const Icon(Icons.schedule, size: 16),
                            label: const Text('Pick Time'),
                          ),
                        ),
                      ],
                    ),
                  ],
                  if (_kind == ReminderKind.recurring) ...[
                    const SizedBox(height: 12),
                    RecurringRuleFields(
                      draft: _recurringDraft,
                      intervalController: _intervalValueController,
                      maxOccurrencesController: _maxOccurrencesController,
                      onChanged: () => setState(() {}),
                      onPickActiveStart: () => _pickActiveMinutes(true),
                      onPickActiveEnd: () => _pickActiveMinutes(false),
                      onPickEndAt: _pickEndAt,
                    ),
                  ],
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: RetroTogglePill(
                          key: const Key('alert_mode_normal_button'),
                          label: 'Normal',
                          selected: _alertMode == AlertMode.normal,
                          activeColor: accent,
                          padding: const EdgeInsets.symmetric(vertical: 10),
                          onTap: () => _selectAlertMode(AlertMode.normal),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: RetroTogglePill(
                          key: const Key('alert_mode_alarm_button'),
                          label: 'Alarm',
                          selected: _alertMode == AlertMode.alarm,
                          activeColor: TooDooColors.urgencyCoral,
                          padding: const EdgeInsets.symmetric(vertical: 10),
                          onTap: () => _selectAlertMode(AlertMode.alarm),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  RetroSwitchCard(
                    switchKey: const Key('sticky_toggle_switch'),
                    label: 'Sticky after trigger',
                    value: _sticky,
                    activeColor: accent,
                    onChanged: (value) => setState(() {
                      _stickyEditedManually = true;
                      _sticky = value;
                    }),
                  ),
                  const SizedBox(height: 8),
                  RetroSwitchCard(
                    switchKey: const Key('follow_up_nag_toggle'),
                    label: 'Follow-Up Nag when Due',
                    value: _nagEnabled,
                    activeColor: accent,
                    onChanged: (v) => setState(() => _nagEnabled = v),
                    child: _nagEnabled
                        ? Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: Row(
                              children: [
                                Expanded(
                                  child: TextField(
                                    key: const Key(
                                      'follow_up_nag_minutes_field',
                                    ),
                                    controller: _nagMinutesController,
                                    keyboardType: TextInputType.number,
                                    decoration: const InputDecoration(
                                      labelText: 'Every (min)',
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: TextField(
                                    key: const Key('follow_up_nag_max_field'),
                                    controller: _nagMaxController,
                                    keyboardType: TextInputType.number,
                                    decoration: const InputDecoration(
                                      labelText: 'Max nags',
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          )
                        : null,
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          FilledButton(
            key: const Key('quick_create_save_button'),
            onPressed: _saving ? null : _save,
            style: FilledButton.styleFrom(
              backgroundColor: accent,
              foregroundColor: TooDooColors.canvas,
              padding: const EdgeInsets.symmetric(vertical: 14),
            ),
            child: Text(isEditing ? 'Update Reminder' : 'Save Reminder'),
          ),
          if (isEditing) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    key: const Key('edit_archive_button'),
                    onPressed: _saving
                        ? null
                        : () =>
                              Navigator.of(context)
                                  .pop(QuickSheetResult.archived),
                    style: OutlinedButton.styleFrom(
                      side: const BorderSide(color: TooDooColors.border),
                      foregroundColor: TooDooColors.textMuted,
                    ),
                    child: const Text('Archive'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton(
                    key: const Key('edit_delete_button'),
                    onPressed: _saving
                        ? null
                        : () =>
                              Navigator.of(context)
                                  .pop(QuickSheetResult.deleted),
                    style: OutlinedButton.styleFrom(
                      side: const BorderSide(color: TooDooColors.urgencyCoral),
                      foregroundColor: TooDooColors.urgencyCoral,
                    ),
                    child: const Text('Delete'),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
