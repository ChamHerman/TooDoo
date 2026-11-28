import 'package:flutter/material.dart';

import '../application/reminder_coordinator.dart';
import '../domain/reminder.dart';
import 'time_formatting.dart';
import 'toodoo_theme.dart';

/// Bottom sheet for creating or editing a one-shot exact-datetime [Reminder].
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
  late DateTime _selectedDateTime;
  late AlertMode _alertMode;
  late bool _sticky;
  String? _validationError;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final existing = widget.existing;
    _titleController = TextEditingController(text: existing?.title ?? '');
    _notesController = TextEditingController(text: existing?.notes ?? '');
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
  }

  @override
  void dispose() {
    _titleController.dispose();
    _notesController.dispose();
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

  Future<void> _save() async {
    final title = _titleController.text.trim();
    if (title.isEmpty) {
      setState(() => _validationError = 'Enter a reminder title');
      return;
    }

    final existing = widget.existing;
    final now = widget.coordinator.currentTime;
    final allowsPastDue = existing?.state == ReminderState.due;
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
    );
    if (existing == null) {
      await widget.coordinator.createOneShotReminder(input);
    } else {
      await widget.coordinator.updateOneShotReminder(
        id: existing.id,
        input: input,
      );
    }

    if (mounted) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    final accent = Theme.of(context).colorScheme.primary;
    final isEditing = widget.existing != null;

    return Container(
      decoration: const BoxDecoration(
        color: TooDooColors.surface,
        border: Border(top: BorderSide(color: TooDooColors.border)),
        borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
      ),
      padding: EdgeInsets.fromLTRB(16, 16, 16, 16 + bottomInset),
      child: SingleChildScrollView(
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
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    key: const Key('pick_date_button'),
                    onPressed: _pickDate,
                    style: OutlinedButton.styleFrom(
                      side: const BorderSide(color: TooDooColors.border),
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
                      side: const BorderSide(color: TooDooColors.border),
                      foregroundColor: TooDooColors.textPrimary,
                    ),
                    icon: const Icon(Icons.schedule, size: 16),
                    label: const Text('Pick Time'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: _ModeToggleButton(
                    key: const Key('alert_mode_normal_button'),
                    label: 'Normal',
                    selected: _alertMode == AlertMode.normal,
                    activeColor: accent,
                    onTap: () => setState(() => _alertMode = AlertMode.normal),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _ModeToggleButton(
                    key: const Key('alert_mode_alarm_button'),
                    label: 'Alarm',
                    selected: _alertMode == AlertMode.alarm,
                    activeColor: TooDooColors.urgencyCoral,
                    onTap: () => setState(() => _alertMode = AlertMode.alarm),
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
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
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
            const SizedBox(height: 14),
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
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: selected ? activeColor : TooDooColors.textMuted,
          ),
        ),
      ),
    );
  }
}
