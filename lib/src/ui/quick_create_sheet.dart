import 'package:flutter/material.dart';

import '../application/reminder_coordinator.dart';
import '../domain/reminder.dart';
import '../domain/schedule_rule.dart';
import 'recurring_rule_fields.dart';
import 'time_formatting.dart';
import 'toodoo_theme.dart';

/// Bottom sheet for creating or editing Datetime, Countdown, or Recurring Reminders.
class QuickCreateSheet extends StatefulWidget {
  const QuickCreateSheet({
    super.key,
    required this.coordinator,
    this.existing,
  });

  final ReminderCoordinator coordinator;
  final Reminder? existing;

  @override
  State<QuickCreateSheet> createState() => _QuickCreateSheetState();
}

class _QuickCreateSheetState extends State<QuickCreateSheet> {
  late final TextEditingController _titleController;
  late final TextEditingController _notesController;
  late final TextEditingController _countdownMinutesController;
  late final TextEditingController _intervalValueController;
  late final TextEditingController _maxOccurrencesController;

  late ReminderKind _kind;
  late DateTime _selectedDateTime;
  late AlertMode _alertMode;
  late bool _sticky;
  late IntervalUnit _intervalUnit;
  late AnchorMode _anchorMode;
  late int _weekdaysMask;
  late bool _activeHoursEnabled;
  late int _activeStartMinutes;
  late int _activeEndMinutes;
  late TimezoneAnchor _timezoneAnchor;
  DateTime? _endAt;

  String? _validationError;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final existing = widget.existing;
    final rule = existing?.scheduleRule;

    _titleController = TextEditingController(text: existing?.title ?? '');
    _notesController = TextEditingController(text: existing?.notes ?? '');
    _countdownMinutesController = TextEditingController(text: '15');
    _intervalValueController = TextEditingController(
      text: (rule?.intervalValue ?? 30).toString(),
    );
    _maxOccurrencesController = TextEditingController(
      text: rule?.maxOccurrences?.toString() ?? '',
    );

    _kind = existing?.kind ?? ReminderKind.oneShotDatetime;
    final defaultTime = widget.coordinator.currentTime.add(
      const Duration(hours: 1),
    );
    _selectedDateTime =
        existing?.nextTriggerAt ??
        DateTime(
          defaultTime.year,
          defaultTime.month,
          defaultTime.day,
          defaultTime.hour,
          defaultTime.minute,
        );
    _alertMode = existing?.alertMode ?? AlertMode.normal;
    _sticky = existing?.sticky ?? false;
    _intervalUnit = rule?.intervalUnit ?? IntervalUnit.minutes;
    _anchorMode = rule?.anchorMode ?? AnchorMode.fixedClock;
    _weekdaysMask = rule?.weekdaysMask ?? WeekdayMask.all;
    _activeHoursEnabled = rule?.hasActiveHours ?? false;
    _activeStartMinutes = rule?.activeHoursStartMinutes ?? (8 * 60);
    _activeEndMinutes = rule?.activeHoursEndMinutes ?? (22 * 60);
    _timezoneAnchor = existing?.timezoneAnchor ?? TimezoneAnchor.wallClock;
    _endAt = rule?.endAt;
  }

  @override
  void dispose() {
    _titleController.dispose();
    _notesController.dispose();
    _countdownMinutesController.dispose();
    _intervalValueController.dispose();
    _maxOccurrencesController.dispose();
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
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(_selectedDateTime),
    );
    if (picked == null || !mounted) {
      return;
    }
    setState(() {
      _selectedDateTime = DateTime(
        _selectedDateTime.year,
        _selectedDateTime.month,
        _selectedDateTime.day,
        picked.hour,
        picked.minute,
      );
      _validationError = null;
    });
  }

  Future<void> _pickActiveMinutes(bool isStart) async {
    final current = isStart ? _activeStartMinutes : _activeEndMinutes;
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay(hour: current ~/ 60, minute: current % 60),
    );
    if (picked == null || !mounted) {
      return;
    }
    final minutes = (picked.hour * 60) + picked.minute;
    setState(() {
      if (isStart) {
        _activeStartMinutes = minutes;
      } else {
        _activeEndMinutes = minutes;
      }
    });
  }

  Future<void> _pickEndAt() async {
    final now = widget.coordinator.currentTime;
    final picked = await showDatePicker(
      context: context,
      initialDate: _endAt ?? _selectedDateTime,
      firstDate: DateTime(now.year, now.month, now.day),
      lastDate: DateTime(now.year + 10),
    );
    if (picked == null || !mounted) {
      return;
    }
    setState(() {
      _endAt = DateTime(picked.year, picked.month, picked.day, 23, 59);
    });
  }

  void _applyCountdownPreset(int minutes) {
    setState(() {
      _countdownMinutesController.text = minutes.toString();
      _selectedDateTime = widget.coordinator.currentTime.add(
        Duration(minutes: minutes),
      );
      _validationError = null;
    });
  }

  Future<void> _save() async {
    final title = _titleController.text.trim();
    if (title.isEmpty) {
      setState(() => _validationError = 'Enter a reminder title');
      return;
    }

    final now = widget.coordinator.currentTime;
    final existing = widget.existing;
    final allowsPastDue = existing?.state == ReminderState.due;

    if (_kind == ReminderKind.countdown) {
      final offsetMinutes = int.tryParse(
        _countdownMinutesController.text.trim(),
      );
      if (offsetMinutes == null || offsetMinutes < 1) {
        setState(() => _validationError = 'Enter at least 1 minute');
        return;
      }
      setState(() {
        _validationError = null;
        _saving = true;
      });
      await widget.coordinator.createCountdownReminder(
        CountdownReminderInput(
          title: title,
          notes: _notesController.text,
          offset: Duration(minutes: offsetMinutes),
          alertMode: _alertMode,
          sticky: _sticky,
        ),
      );
    } else if (_kind == ReminderKind.recurring) {
      final intervalValue = int.tryParse(_intervalValueController.text.trim());
      if (intervalValue == null || intervalValue < 1) {
        setState(() => _validationError = 'Interval must be at least 1');
        return;
      }
      if ((_weekdaysMask & WeekdayMask.all) == 0) {
        setState(() => _validationError = 'Select at least one weekday');
        return;
      }
      final maxRaw = _maxOccurrencesController.text.trim();
      final maxOccurrences = maxRaw.isEmpty ? null : int.tryParse(maxRaw);
      if (maxRaw.isNotEmpty && (maxOccurrences == null || maxOccurrences < 1)) {
        setState(() => _validationError = 'Max count must be positive');
        return;
      }
      final rule = ScheduleRule(
        intervalValue: intervalValue,
        intervalUnit: _intervalUnit,
        anchorMode: _anchorMode,
        activeHoursStartMinutes: _activeHoursEnabled
            ? _activeStartMinutes
            : null,
        activeHoursEndMinutes: _activeHoursEnabled ? _activeEndMinutes : null,
        weekdaysMask: _weekdaysMask,
        endAt: _endAt,
        maxOccurrences: maxOccurrences,
      );
      final firstTrigger =
          existing == null && !_selectedDateTime.isAfter(now)
          ? ScheduleCalculator.computeNextTrigger(
                  anchorTime: now,
                  rule: rule,
                  totalIssuedCount: 0,
                ) ??
                now
          : _selectedDateTime;

      setState(() {
        _validationError = null;
        _saving = true;
      });
      final input = RecurringReminderInput(
        title: title,
        notes: _notesController.text,
        firstTriggerAt: firstTrigger,
        rule: rule,
        alertMode: _alertMode,
        sticky: _sticky,
        timezoneAnchor: _timezoneAnchor,
      );
      if (existing == null) {
        await widget.coordinator.createRecurringReminder(input);
      } else {
        await widget.coordinator.updateRecurringReminder(
          id: existing.id,
          input: input,
        );
      }
    } else {
      if (!allowsPastDue && !_selectedDateTime.isAfter(now)) {
        setState(() => _validationError = 'Choose a future date and time');
        return;
      }
      setState(() {
        _validationError = null;
        _saving = true;
      });
      final input = OneShotReminderInput(
        title: title,
        notes: _notesController.text,
        triggerAt: _selectedDateTime,
        alertMode: _alertMode,
        sticky: _sticky,
        timezoneAnchor: _timezoneAnchor,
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

    if (mounted) {
      Navigator.of(context).pop();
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
                          child: _ModeToggleButton(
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
                          child: _ModeToggleButton(
                            key: const Key('kind_countdown_tab'),
                            label: 'Countdown',
                            selected: _kind == ReminderKind.countdown,
                            activeColor: accent,
                            onTap: () {
                              setState(() => _kind = ReminderKind.countdown);
                              _applyCountdownPreset(
                                int.tryParse(
                                      _countdownMinutesController.text,
                                    ) ??
                                    15,
                              );
                            },
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: _ModeToggleButton(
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
                    TextField(
                      key: const Key('countdown_custom_minutes_field'),
                      controller: _countdownMinutesController,
                      keyboardType: TextInputType.number,
                      onChanged: (raw) {
                        final parsed = int.tryParse(raw.trim());
                        if (parsed != null && parsed > 0) {
                          setState(() {
                            _selectedDateTime = widget.coordinator.currentTime
                                .add(Duration(minutes: parsed));
                          });
                        }
                      },
                      decoration: const InputDecoration(
                        labelText: 'Minutes from now',
                      ),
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
                      intervalController: _intervalValueController,
                      intervalUnit: _intervalUnit,
                      anchorMode: _anchorMode,
                      weekdaysMask: _weekdaysMask,
                      activeHoursEnabled: _activeHoursEnabled,
                      activeStartMinutes: _activeStartMinutes,
                      activeEndMinutes: _activeEndMinutes,
                      timezoneAnchor: _timezoneAnchor,
                      maxOccurrencesController: _maxOccurrencesController,
                      endAt: _endAt,
                      onUnitChanged: (unit) =>
                          setState(() => _intervalUnit = unit),
                      onAnchorChanged: (anchor) =>
                          setState(() => _anchorMode = anchor),
                      onWeekdaysChanged: (mask) =>
                          setState(() => _weekdaysMask = mask),
                      onActiveHoursToggled: (v) =>
                          setState(() => _activeHoursEnabled = v),
                      onPickActiveStart: () => _pickActiveMinutes(true),
                      onPickActiveEnd: () => _pickActiveMinutes(false),
                      onTimezoneAnchorChanged: (tz) =>
                          setState(() => _timezoneAnchor = tz),
                      onPickEndAt: _pickEndAt,
                      onClearEndAt: () => setState(() => _endAt = null),
                      onIntervalChanged: () => setState(() {}),
                    ),
                  ],
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: _ModeToggleButton(
                          key: const Key('alert_mode_normal_button'),
                          label: 'Normal',
                          selected: _alertMode == AlertMode.normal,
                          activeColor: accent,
                          onTap: () =>
                              setState(() => _alertMode = AlertMode.normal),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: _ModeToggleButton(
                          key: const Key('alert_mode_alarm_button'),
                          label: 'Alarm',
                          selected: _alertMode == AlertMode.alarm,
                          activeColor: TooDooColors.urgencyCoral,
                          onTap: () =>
                              setState(() => _alertMode = AlertMode.alarm),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Container(
                    decoration: BoxDecoration(
                      color: TooDooColors.surfaceElevated,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: TooDooColors.border),
                    ),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 4,
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text(
                          'Sticky after trigger',
                          style: TextStyle(color: TooDooColors.textPrimary),
                        ),
                        Switch(
                          key: const Key('sticky_toggle_switch'),
                          value: _sticky,
                          activeThumbColor: accent,
                          onChanged: (value) => setState(() => _sticky = value),
                        ),
                      ],
                    ),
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
        ],
      ),
    );
  }
}

class _ModeToggleButton extends StatelessWidget {
  const _ModeToggleButton({
    super.key,
    required this.label,
    required this.selected,
    required this.activeColor,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final Color activeColor;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 10),
        decoration: BoxDecoration(
          color: selected
              ? activeColor.withValues(alpha: 0.16)
              : TooDooColors.surfaceElevated,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: selected ? activeColor : TooDooColors.border,
          ),
        ),
        alignment: Alignment.center,
        child: Text(
          label,
          style: TooDooTheme.monoNumeric.copyWith(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: selected ? activeColor : TooDooColors.textMuted,
          ),
        ),
      ),
    );
  }
}
