import 'package:flutter/material.dart';

import '../application/reminder_coordinator.dart';
import '../domain/reminder.dart';
import 'retro_controls.dart';
import 'time_formatting.dart';
import 'toodoo_theme.dart';

/// Displays one chronological History timeline (Completed, Archived, Occurrences)
/// and a separate 7-day Trash view for Deleted Reminders.
class HistoryTrashScreen extends StatefulWidget {
  const HistoryTrashScreen({super.key, required this.coordinator});

  final ReminderCoordinator coordinator;

  @override
  State<HistoryTrashScreen> createState() => _HistoryTrashScreenState();
}

class _HistoryTrashScreenState extends State<HistoryTrashScreen> {
  bool _showingTrash = false;
  HistorySnapshot? _history;
  List<Reminder> _deletedReminders = const [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    widget.coordinator.addListener(_onCoordinatorChanged);
    _reload();
  }

  @override
  void dispose() {
    widget.coordinator.removeListener(_onCoordinatorChanged);
    super.dispose();
  }

  void _onCoordinatorChanged() {
    _reload();
  }

  Future<void> _reload() async {
    final history = await widget.coordinator.loadHistory();
    final deleted = await widget.coordinator.loadTrash();
    if (!mounted) {
      return;
    }
    setState(() {
      _history = history;
      _deletedReminders = deleted;
      _loading = false;
    });
  }

  Future<void> _restore(Reminder reminder) async {
    await widget.coordinator.restoreReminder(reminder.id);
  }

  Future<void> _deleteForever(Reminder reminder) async {
    await widget.coordinator.permanentlyDeleteReminder(reminder.id);
  }

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    return Scaffold(
      backgroundColor: TooDooColors.canvas,
      appBar: AppBar(
        backgroundColor: TooDooColors.canvas,
        elevation: 0,
        title: Text(
          'HISTORY & TRASH',
          style: TooDooTheme.monoNumeric.copyWith(
            fontSize: 14,
            fontWeight: FontWeight.w700,
            letterSpacing: 1.4,
          ),
        ),
        bottom: const PreferredSize(
          preferredSize: Size.fromHeight(1),
          child: Divider(height: 1, thickness: 1, color: TooDooColors.border),
        ),
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: Row(
              children: [
                Expanded(
                  child: RetroTogglePill(
                    key: const Key('history_tab'),
                    label: 'History',
                    selected: !_showingTrash,
                    activeColor: accent,
                    onTap: () => setState(() => _showingTrash = false),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: RetroTogglePill(
                    key: const Key('trash_tab'),
                    label: 'Trash (${_deletedReminders.length})',
                    selected: _showingTrash,
                    activeColor: TooDooColors.urgencyCoral,
                    onTap: () => setState(() => _showingTrash = true),
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _showingTrash
                ? _buildTrashList()
                : _buildHistoryList(accent),
          ),
        ],
      ),
    );
  }

  Widget _buildHistoryList(Color accent) {
    final history = _history;
    if (history == null) {
      return const SizedBox.shrink();
    }
    final entries = <_TimelineEntry>[
      for (final r in history.archivedOrCompletedReminders)
        _TimelineEntry(
          title: r.title,
          badge: r.state == ReminderState.archived ? 'ARCHIVED' : 'COMPLETED',
          badgeColor: r.state == ReminderState.archived
              ? TooDooColors.textMuted
              : accent,
          timestamp: r.updatedAt,
        ),
      for (final occ in history.completedOccurrences)
        _TimelineEntry(
          title:
              history.titlesByReminderId[occ.reminderId] ??
              'Recurring Schedule',
          badge: occ.missedCount > 1
              ? 'OCCURRENCE ×${occ.missedCount}'
              : 'OCCURRENCE',
          badgeColor: accent,
          timestamp: occ.resolvedAt ?? occ.firedAt,
        ),
    ]..sort((a, b) => b.timestamp.compareTo(a.timestamp));

    if (entries.isEmpty) {
      return Center(
        child: Text(
          'NO HISTORY YET',
          style: TooDooTheme.monoNumeric.copyWith(
            color: TooDooColors.textMuted,
          ),
        ),
      );
    }

    return ListView.separated(
      padding: const EdgeInsets.all(16),
      itemCount: entries.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (_, index) {
        final entry = entries[index];
        return RetroSurfaceCard(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                entry.title,
                style: const TextStyle(
                  color: TooDooColors.textPrimary,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 4),
              Row(
                children: [
                  Text(
                    entry.badge,
                    style: TooDooTheme.monoNumeric.copyWith(
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      color: entry.badgeColor,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Text(
                    formatDateTimeStamp(entry.timestamp),
                    style: TooDooTheme.monoNumeric.copyWith(
                      fontSize: 11,
                      color: TooDooColors.textMuted,
                    ),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildTrashList() {
    if (_deletedReminders.isEmpty) {
      return Center(
        child: Text(
          'TRASH IS EMPTY',
          style: TooDooTheme.monoNumeric.copyWith(
            color: TooDooColors.textMuted,
          ),
        ),
      );
    }
    final now = widget.coordinator.currentTime;
    return ListView.separated(
      padding: const EdgeInsets.all(16),
      itemCount: _deletedReminders.length,
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemBuilder: (_, index) {
        final reminder = _deletedReminders[index];
        final daysLeft = reminder.trashDaysRemaining(now);
        return RetroSurfaceCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Text(
                      reminder.title,
                      style: const TextStyle(
                        color: TooDooColors.textPrimary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Text(
                    '${daysLeft}d left',
                    style: TooDooTheme.monoNumeric.copyWith(
                      fontSize: 11,
                      color: TooDooColors.textMuted,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  OutlinedButton(
                    key: Key('trash_restore_${reminder.id}'),
                    onPressed: () => _restore(reminder),
                    child: const Text('Restore'),
                  ),
                  const SizedBox(width: 8),
                  TextButton(
                    key: Key('trash_delete_forever_${reminder.id}'),
                    onPressed: () => _deleteForever(reminder),
                    child: const Text(
                      'Delete Forever',
                      style: TextStyle(color: TooDooColors.urgencyCoral),
                    ),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}

class _TimelineEntry {
  const _TimelineEntry({
    required this.title,
    required this.badge,
    required this.badgeColor,
    required this.timestamp,
  });

  final String title;
  final String badge;
  final Color badgeColor;
  final DateTime timestamp;
}
