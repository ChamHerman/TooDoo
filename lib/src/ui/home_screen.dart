import 'dart:async';

import 'package:flutter/material.dart';

import '../application/reminder_coordinator.dart';
import '../domain/assistant_models.dart';
import '../domain/reminder.dart';
import 'alarm_queue_card.dart';
import 'assistant_sheet.dart';
import 'health_check_banner.dart';
import 'history_trash_screen.dart';
import 'quick_create_sheet.dart';
import 'quiet_hours_sheet.dart';
import 'retro_controls.dart';
import 'settings_screen.dart';
import 'time_formatting.dart';
import 'toodoo_theme.dart';

/// Primary single-timeline screen displaying Due, Scheduled, and Recurring items.
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, required this.coordinator});

  final ReminderCoordinator coordinator;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  Timer? _tickTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.coordinator.addListener(_onCoordinatorChanged);
    _tickTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      _refreshDueAndCountdown();
    });
    _scheduleTapConsume();
  }

  @override
  void didUpdateWidget(covariant HomeScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.coordinator != widget.coordinator) {
      oldWidget.coordinator.removeListener(_onCoordinatorChanged);
      widget.coordinator.addListener(_onCoordinatorChanged);
      _scheduleTapConsume();
    }
  }

  @override
  void dispose() {
    widget.coordinator.removeListener(_onCoordinatorChanged);
    _tickTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _onCoordinatorChanged() {
    if (widget.coordinator.queuedTapReminderId != null) {
      _scheduleTapConsume();
    }
  }

  void _scheduleTapConsume() {
    if (widget.coordinator.queuedTapReminderId == null) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _consumeQueuedTap();
    });
  }

  Future<void> _consumeQueuedTap() async {
    if (!mounted) {
      return;
    }
    final reminderId = widget.coordinator.consumeQueuedTapReminderId();
    if (reminderId == null) {
      return;
    }
    Navigator.of(context).popUntil((route) => route.isFirst);
    final queue = widget.coordinator.ringingAlarmQueue;
    if (queue.length >= 2 && queue.any((r) => r.id == reminderId)) {
      return;
    }
    final target = await widget.coordinator.findReminderById(reminderId);
    if (!mounted || target == null) {
      return;
    }
    final isActionableState =
        target.state == ReminderState.scheduled ||
        target.state == ReminderState.due ||
        target.state == ReminderState.snoozed;
    if (!isActionableState) {
      return;
    }
    await _openQuickCreate(context, existing: target);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _refreshDueAndCountdown();
    }
  }

  Future<void> _refreshDueAndCountdown() async {
    await widget.coordinator.runPeriodicMaintenance();
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _openQuickCreate(
    BuildContext context, {
    Reminder? existing,
    AssistantReminderDraft? initialDraft,
  }) async {
    final result = await showModalBottomSheet<QuickSheetResult>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => QuickCreateSheet(
        coordinator: widget.coordinator,
        existing: existing,
        initialDraft: initialDraft,
      ),
    );
    if (!context.mounted || existing == null || result == null) {
      return;
    }
    if (result == QuickSheetResult.archived) {
      await widget.coordinator.archiveReminder(existing.id);
    } else if (result == QuickSheetResult.deleted) {
      await widget.coordinator.deleteReminder(existing.id);
      if (!context.mounted) {
        return;
      }
      showRetroSnackBar(
        context,
        'Moved "${existing.title}" to Trash',
        action: SnackBarAction(
          label: 'Undo',
          textColor: Theme.of(context).colorScheme.primary,
          onPressed: () => widget.coordinator.restoreReminder(existing.id),
        ),
      );
    }
  }

  void _openHistory(BuildContext context) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => HistoryTrashScreen(coordinator: widget.coordinator),
      ),
    );
  }

  void _openSettings(BuildContext context) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => SettingsScreen(coordinator: widget.coordinator),
      ),
    );
  }

  void _openQuietHours(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => QuietHoursSheet(coordinator: widget.coordinator),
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
      await widget.coordinator.snoozeReminder(
        reminder.id,
        Duration(minutes: minutes),
      );
    }
  }

  Future<void> _openAssistant(BuildContext context) async {
    final result = await showModalBottomSheet<AssistantSheetResult>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => AssistantSheet(coordinator: widget.coordinator),
    );
    if (!context.mounted || result == null) {
      return;
    }
    if (result.savedReminder != null) {
      showRetroSnackBar(context, 'Scheduled "${result.savedReminder!.title}"');
      return;
    }
    if (result.actionSummary != null) {
      showRetroSnackBar(context, result.actionSummary!);
      return;
    }
    if (result.existingToEdit != null) {
      await _openQuickCreate(
        context,
        existing: result.existingToEdit,
        initialDraft: result.draftToEdit,
      );
      return;
    }
    if (result.draftToEdit != null) {
      await _openQuickCreate(context, initialDraft: result.draftToEdit);
    }
  }

  List<Widget> _buildReminderSection({
    required BuildContext context,
    required Key headerKey,
    required String title,
    required Color accentColor,
    required List<Reminder> reminders,
    required DateTime now,
    required bool includeDueActions,
  }) {
    if (reminders.isEmpty) {
      return const [];
    }
    return [
      _SectionHeader(
        key: headerKey,
        title: '$title (${reminders.length})',
        accentColor: accentColor,
      ),
      const SizedBox(height: 8),
      for (final reminder in reminders) ...[
        _ReminderCard(
          reminder: reminder,
          now: now,
          onTap: () => _openQuickCreate(context, existing: reminder),
          onComplete: includeDueActions
              ? () => widget.coordinator.completeReminder(reminder.id)
              : null,
          onSnooze15m: includeDueActions
              ? () => widget.coordinator.snoozeReminder(
                  reminder.id,
                  const Duration(minutes: 15),
                )
              : null,
          onSnooze1h: includeDueActions
              ? () => widget.coordinator.snoozeReminder(
                  reminder.id,
                  const Duration(hours: 1),
                )
              : null,
          onCustomSnooze: includeDueActions
              ? () => _promptCustomSnooze(context, reminder)
              : null,
        ),
        const SizedBox(height: 10),
      ],
    ];
  }

  @override
  Widget build(BuildContext context) {
    final coordinator = widget.coordinator;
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
              builder: (context, _) {
                final accent = Theme.of(context).colorScheme.primary;
                return Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      key: const Key('quiet_hours_button'),
                      tooltip: 'Quiet Hours',
                      onPressed: () => _openQuietHours(context),
                      icon: Icon(
                        coordinator.quietHours.enabled
                            ? Icons.bedtime
                            : Icons.bedtime_outlined,
                        size: 18,
                        color: coordinator.quietHours.enabled
                            ? accent
                            : TooDooColors.textMuted,
                      ),
                    ),
                    Text(
                      formatDateTimeStamp(coordinator.currentTime),
                      style: TooDooTheme.monoNumeric.copyWith(
                        fontSize: 12,
                        color: TooDooColors.textMuted,
                      ),
                    ),
                  ],
                );
              },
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
          final alarmQueue = coordinator.ringingAlarmQueue;
          final showUnifiedQueue = alarmQueue.length >= 2;
          final queuedIds = showUnifiedQueue
              ? alarmQueue.map((r) => r.id).toSet()
              : const <String>{};

          final due = coordinator.dueReminders
              .where((r) => !queuedIds.contains(r.id))
              .toList(growable: false);
          final scheduled = coordinator.scheduledReminders;
          final recurring = coordinator.recurringSchedules
              .where((r) => r.state != ReminderState.due)
              .toList(growable: false);
          final showHealthBanner = !coordinator.healthCheckStatus.isHealthy;
          final timelineEmpty =
              !showUnifiedQueue &&
              due.isEmpty &&
              scheduled.isEmpty &&
              recurring.isEmpty;
          if (!showHealthBanner && timelineEmpty) {
            return Center(
              child: Text(
                'NO REMINDERS YET',
                style: TooDooTheme.monoNumeric.copyWith(
                  fontSize: 13,
                  letterSpacing: 1.4,
                  color: TooDooColors.textMuted,
                ),
              ),
            );
          }

          final now = coordinator.currentTime;
          final accent = Theme.of(context).colorScheme.primary;
          return ListView(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
            children: [
              if (showHealthBanner) ...[
                HealthCheckBanner(
                  status: coordinator.healthCheckStatus,
                  onOpenIssue: coordinator.openHealthCheckSetting,
                ),
                const SizedBox(height: 14),
              ],
              if (timelineEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 96),
                  child: Center(
                    child: Text(
                      'NO REMINDERS YET',
                      style: TooDooTheme.monoNumeric.copyWith(
                        fontSize: 13,
                        letterSpacing: 1.4,
                        color: TooDooColors.textMuted,
                      ),
                    ),
                  ),
                ),
              if (showUnifiedQueue) ...[
                UnifiedAlarmQueueCard(
                  reminders: alarmQueue,
                  onCompleteItem: coordinator.completeReminder,
                  onSnooze15mItem: (id) => coordinator.snoozeReminder(
                    id,
                    const Duration(minutes: 15),
                  ),
                  onCompleteAll: coordinator.completeAllRingingAlarms,
                  onSnoozeAll15m: () => coordinator.snoozeAllRingingAlarms(
                    const Duration(minutes: 15),
                  ),
                ),
                const SizedBox(height: 14),
              ],
              ..._buildReminderSection(
                context: context,
                headerKey: const Key('due_section_header'),
                title: 'DUE',
                accentColor: TooDooColors.urgencyCoral,
                reminders: due,
                now: now,
                includeDueActions: true,
              ),
              if (due.isNotEmpty &&
                  (scheduled.isNotEmpty || recurring.isNotEmpty))
                const SizedBox(height: 8),
              ..._buildReminderSection(
                context: context,
                headerKey: const Key('scheduled_section_header'),
                title: 'SCHEDULED',
                accentColor: accent,
                reminders: scheduled,
                now: now,
                includeDueActions: false,
              ),
              if (scheduled.isNotEmpty && recurring.isNotEmpty)
                const SizedBox(height: 8),
              ..._buildReminderSection(
                context: context,
                headerKey: const Key('recurring_section_header'),
                title: 'RECURRING',
                accentColor: accent,
                reminders: recurring,
                now: now,
                includeDueActions: false,
              ),
            ],
          );
        },
      ),
      bottomNavigationBar: _BottomThumbBar(
        onHistoryTap: () => _openHistory(context),
        onSettingsTap: () => _openSettings(context),
        onAddTap: () => _openQuickCreate(context),
        onAssistantTap: () => _openAssistant(context),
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
    this.onComplete,
    this.onSnooze15m,
    this.onSnooze1h,
    this.onCustomSnooze,
  });

  final Reminder reminder;
  final DateTime now;
  final VoidCallback onTap;
  final VoidCallback? onComplete;
  final VoidCallback? onSnooze15m;
  final VoidCallback? onSnooze1h;
  final VoidCallback? onCustomSnooze;

  @override
  Widget build(BuildContext context) {
    final isDue = reminder.state == ReminderState.due;
    final accent = Theme.of(context).colorScheme.primary;
    final borderColor = isDue ? TooDooColors.urgencyCoral : TooDooColors.border;
    final rule = reminder.scheduleRule;
    final activeHoursLabel = rule?.formatActiveHoursLabel();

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
                if (isDue && reminder.missedCount > 1) ...[
                  _TagBadge(
                    label: 'MISSED ×${reminder.missedCount}',
                    color: TooDooColors.urgencyCoral,
                  ),
                  const SizedBox(width: 6),
                ],
                if (reminder.alertMode == AlertMode.alarm)
                  const _TagBadge(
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
            if (rule != null || reminder.followUpNag != null) ...[
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  if (rule != null)
                    _TagBadge(label: rule.formatIntervalBadge(), color: accent),
                  if (activeHoursLabel != null)
                    _TagBadge(
                      label: activeHoursLabel,
                      color: TooDooColors.textMuted,
                    ),
                  if (reminder.followUpNag != null)
                    _TagBadge(
                      label: 'NAG ${reminder.followUpNag!.intervalMinutes}M',
                      color: TooDooColors.textMuted,
                    ),
                ],
              ),
            ],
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
                  formatDateTimeStamp(
                    isDue ? reminder.scheduledAt : reminder.nextTriggerAt,
                  ),
                  style: TooDooTheme.monoNumeric.copyWith(
                    fontSize: 12,
                    color: TooDooColors.textMuted,
                  ),
                ),
                Text(
                  formatRelativeCountdown(
                    now,
                    isDue ? reminder.scheduledAt : reminder.nextTriggerAt,
                  ),
                  style: TooDooTheme.monoNumeric.copyWith(
                    fontSize: 12,
                    color: isDue ? TooDooColors.urgencyCoral : accent,
                  ),
                ),
              ],
            ),
            if (isDue && onComplete != null) ...[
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
                    onTap: onComplete!,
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
              key: const Key('thumb_history_button'),
              onPressed: onHistoryTap,
              child: const Text(
                'History',
                style: TextStyle(color: TooDooColors.textMuted),
              ),
            ),
            TextButton(
              key: const Key('thumb_settings_button'),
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
