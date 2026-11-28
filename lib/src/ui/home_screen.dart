import 'package:flutter/material.dart';

import '../application/reminder_coordinator.dart';
import '../domain/reminder.dart';
import 'quick_create_sheet.dart';
import 'time_formatting.dart';
import 'toodoo_theme.dart';

/// Primary single-timeline screen displaying Due, Scheduled, and thumb controls.
class HomeScreen extends StatelessWidget {
  const HomeScreen({super.key, required this.coordinator});

  final ReminderCoordinator coordinator;

  void _openQuickCreate(BuildContext context, {Reminder? existing}) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => QuickCreateSheet(
        coordinator: coordinator,
        existing: existing,
      ),
    );
  }

  Future<void> _promptCustomSnooze(
    BuildContext context,
    Reminder reminder,
  ) async {
    final minutes = await showDialog<int>(
      context: context,
      builder: (_) => const _CustomSnoozeDialog(),
    );
    if (minutes != null) {
      await coordinator.snoozeReminder(reminder.id, Duration(minutes: minutes));
    }
  }

  void _showPendingFeatureNotice(BuildContext context, String featureName) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          backgroundColor: TooDooColors.surfaceElevated,
          content: Text(
            '$featureName will be enabled in a follow-up ticket.',
            style: const TextStyle(color: TooDooColors.textPrimary),
          ),
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: TooDooColors.canvas,
      appBar: AppBar(
        backgroundColor: TooDooColors.canvas,
        elevation: 0,
        title: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              'TOODOO',
              style: TooDooTheme.monoNumeric.copyWith(
                fontSize: 16,
                fontWeight: FontWeight.w700,
                letterSpacing: 2.0,
              ),
            ),
            ListenableBuilder(
              listenable: coordinator,
              builder: (_, _) => Text(
                formatDateTimeStamp(coordinator.clock.now()),
                style: TooDooTheme.monoNumeric.copyWith(
                  fontSize: 12,
                  color: TooDooColors.textMuted,
                ),
              ),
            ),
          ],
        ),
        bottom: const PreferredSize(
          preferredSize: Size.fromHeight(1),
          child: Divider(height: 1, thickness: 1, color: TooDooColors.border),
        ),
      ),
      body: ListenableBuilder(
        listenable: coordinator,
        builder: (context, _) {
          final due = coordinator.dueReminders;
          final scheduled = coordinator.scheduledReminders;
          if (due.isEmpty && scheduled.isEmpty) {
            return Center(
              child: Text(
                'NO ACTIVE REMINDERS',
                style: TooDooTheme.monoNumeric.copyWith(
                  fontSize: 13,
                  letterSpacing: 1.4,
                  color: TooDooColors.textMuted,
                ),
              ),
            );
          }

          return ListView(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
            children: [
              if (due.isNotEmpty) ...[
                _SectionHeader(
                  key: const Key('due_section_header'),
                  title: 'DUE (${due.length})',
                  accentColor: TooDooColors.urgencyCoral,
                ),
                const SizedBox(height: 8),
                for (final reminder in due) ...[
                  _ReminderCard(
                    reminder: reminder,
                    now: coordinator.clock.now(),
                    onTap: () => _openQuickCreate(context, existing: reminder),
                    onDone: () => coordinator.completeReminder(reminder.id),
                    onSnooze15m: () => coordinator.snoozeReminder(
                      reminder.id,
                      const Duration(minutes: 15),
                    ),
                    onSnooze1h: () => coordinator.snoozeReminder(
                      reminder.id,
                      const Duration(hours: 1),
                    ),
                    onCustomSnooze: () =>
                        _promptCustomSnooze(context, reminder),
                  ),
                  const SizedBox(height: 10),
                ],
                const SizedBox(height: 8),
              ],
              if (scheduled.isNotEmpty) ...[
                _SectionHeader(
                  key: const Key('scheduled_section_header'),
                  title: 'SCHEDULED (${scheduled.length})',
                  accentColor: Theme.of(context).colorScheme.primary,
                ),
                const SizedBox(height: 8),
                for (final reminder in scheduled) ...[
                  _ReminderCard(
                    reminder: reminder,
                    now: coordinator.clock.now(),
                    onTap: () => _openQuickCreate(context, existing: reminder),
                  ),
                  const SizedBox(height: 10),
                ],
              ],
            ],
          );
        },
      ),
      bottomNavigationBar: _BottomThumbBar(
        onHistoryTap: () => _showPendingFeatureNotice(context, 'History'),
        onSettingsTap: () => _showPendingFeatureNotice(context, 'Settings'),
        onAddTap: () => _openQuickCreate(context),
        onAssistantTap: () => _showPendingFeatureNotice(context, 'Assistant'),
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({
    super.key,
    required this.title,
    required this.accentColor,
  });

  final String title;
  final Color accentColor;

  @override
  Widget build(BuildContext context) {
    return Text(
      title,
      style: TooDooTheme.monoNumeric.copyWith(
        fontSize: 11,
        fontWeight: FontWeight.w700,
        letterSpacing: 1.4,
        color: accentColor,
      ),
    );
  }
}

class _ReminderCard extends StatelessWidget {
  const _ReminderCard({
    required this.reminder,
    required this.now,
    required this.onTap,
    this.onDone,
    this.onSnooze15m,
    this.onSnooze1h,
    this.onCustomSnooze,
  });

  final Reminder reminder;
  final DateTime now;
  final VoidCallback onTap;
  final VoidCallback? onDone;
  final VoidCallback? onSnooze15m;
  final VoidCallback? onSnooze1h;
  final VoidCallback? onCustomSnooze;

  @override
  Widget build(BuildContext context) {
    final isDue = reminder.state == ReminderState.due;
    final accent = Theme.of(context).colorScheme.primary;
    final borderColor = isDue ? TooDooColors.urgencyCoral : TooDooColors.border;

    return InkWell(
      key: Key('reminder_card_${reminder.id}'),
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        decoration: BoxDecoration(
          color: TooDooColors.surface,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: borderColor),
        ),
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    reminder.title,
                    style: const TextStyle(
                      color: TooDooColors.textPrimary,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (reminder.alertMode == AlertMode.alarm)
                  _TagBadge(
                    label: 'ALARM',
                    color: TooDooColors.urgencyCoral,
                  ),
                if (reminder.sticky) ...[
                  const SizedBox(width: 6),
                  _TagBadge(label: 'STICKY', color: accent),
                ],
                if (reminder.state == ReminderState.snoozed) ...[
                  const SizedBox(width: 6),
                  const _TagBadge(
                    label: 'SNOOZED',
                    color: TooDooColors.textMuted,
                  ),
                ],
              ],
            ),
            if (reminder.notes != null) ...[
              const SizedBox(height: 4),
              Text(
                reminder.notes!,
                style: const TextStyle(
                  color: TooDooColors.textMuted,
                  fontSize: 13,
                ),
              ),
            ],
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  formatDateTimeStamp(reminder.nextTriggerAt),
                  style: TooDooTheme.monoNumeric.copyWith(
                    fontSize: 12,
                    color: TooDooColors.textMuted,
                  ),
                ),
                Text(
                  formatRelativeCountdown(now, reminder.nextTriggerAt),
                  style: TooDooTheme.monoNumeric.copyWith(
                    fontSize: 12,
                    color: isDue ? TooDooColors.urgencyCoral : accent,
                  ),
                ),
              ],
            ),
            if (isDue && onDone != null) ...[
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  _ActionPill(
                    key: Key('done_button_${reminder.id}'),
                    label: 'Done',
                    color: accent,
                    filled: true,
                    onTap: onDone!,
                  ),
                  _ActionPill(
                    key: Key('snooze_15m_${reminder.id}'),
                    label: '+15m',
                    color: TooDooColors.textPrimary,
                    onTap: onSnooze15m!,
                  ),
                  _ActionPill(
                    key: Key('snooze_1h_${reminder.id}'),
                    label: '+1h',
                    color: TooDooColors.textPrimary,
                    onTap: onSnooze1h!,
                  ),
                  _ActionPill(
                    key: Key('snooze_custom_${reminder.id}'),
                    label: 'Custom',
                    color: TooDooColors.textMuted,
                    onTap: onCustomSnooze!,
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _TagBadge extends StatelessWidget {
  const _TagBadge({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: color.withValues(alpha: 0.7)),
      ),
      child: Text(
        label,
        style: TooDooTheme.monoNumeric.copyWith(
          fontSize: 10,
          fontWeight: FontWeight.w700,
          color: color,
        ),
      ),
    );
  }
}

class _ActionPill extends StatelessWidget {
  const _ActionPill({
    super.key,
    required this.label,
    required this.color,
    required this.onTap,
    this.filled = false,
  });

  final String label;
  final Color color;
  final VoidCallback onTap;
  final bool filled;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(6),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: filled ? color : TooDooColors.surfaceElevated,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: filled ? color : TooDooColors.border),
        ),
        child: Text(
          label,
          style: TooDooTheme.monoNumeric.copyWith(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: filled ? TooDooColors.canvas : color,
          ),
        ),
      ),
    );
  }
}

class _BottomThumbBar extends StatelessWidget {
  const _BottomThumbBar({
    required this.onHistoryTap,
    required this.onSettingsTap,
    required this.onAddTap,
    required this.onAssistantTap,
  });

  final VoidCallback onHistoryTap;
  final VoidCallback onSettingsTap;
  final VoidCallback onAddTap;
  final VoidCallback onAssistantTap;

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    return SafeArea(
      top: false,
      child: Container(
        decoration: const BoxDecoration(
          color: TooDooColors.surface,
          border: Border(top: BorderSide(color: TooDooColors.border)),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            TextButton(
              onPressed: onHistoryTap,
              child: const Text(
                'History',
                style: TextStyle(color: TooDooColors.textMuted),
              ),
            ),
            TextButton(
              onPressed: onSettingsTap,
              child: const Text(
                'Settings',
                style: TextStyle(color: TooDooColors.textMuted),
              ),
            ),
            OutlinedButton.icon(
              onPressed: onAssistantTap,
              style: OutlinedButton.styleFrom(
                side: const BorderSide(color: TooDooColors.border),
                foregroundColor: TooDooColors.textPrimary,
              ),
              icon: const Icon(Icons.mic_none, size: 18),
              label: const Text('Mic / AI'),
            ),
            FilledButton(
              key: const Key('thumb_add_button'),
              onPressed: onAddTap,
              style: FilledButton.styleFrom(
                backgroundColor: accent,
                foregroundColor: TooDooColors.canvas,
                minimumSize: const Size(48, 42),
                padding: const EdgeInsets.symmetric(horizontal: 14),
              ),
              child: const Icon(Icons.add),
            ),
          ],
        ),
      ),
    );
  }
}

class _CustomSnoozeDialog extends StatefulWidget {
  const _CustomSnoozeDialog();

  @override
  State<_CustomSnoozeDialog> createState() => _CustomSnoozeDialogState();
}

class _CustomSnoozeDialogState extends State<_CustomSnoozeDialog> {
  final TextEditingController _controller = TextEditingController(text: '30');

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: TooDooColors.surface,
      title: const Text('Custom Snooze (minutes)'),
      content: TextField(
        key: const Key('custom_snooze_minutes_field'),
        controller: _controller,
        keyboardType: TextInputType.number,
        autofocus: true,
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          key: const Key('custom_snooze_confirm_button'),
          onPressed: () {
            final parsed = int.tryParse(_controller.text.trim());
            if (parsed != null && parsed > 0) {
              Navigator.of(context).pop(parsed);
            }
          },
          child: const Text('Snooze'),
        ),
      ],
    );
  }
}
