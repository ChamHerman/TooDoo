import 'package:flutter/material.dart';

import '../application/reminder_coordinator.dart';
import '../domain/reminder.dart';
import 'retro_controls.dart';
import 'time_formatting.dart';
import 'toodoo_theme.dart';

/// Displays resolved History (Completed, Archived, Occurrences) and 7-day Trash.
class HistoryTrashScreen extends StatefulWidget {
  const HistoryTrashScreen({super.key, required this.coordinator});

  final ReminderCoordinator coordinator;

  @override
  State<HistoryTrashScreen> createState() => _HistoryTrashScreenState();
}

class _HistoryTrashScreenState extends State<HistoryTrashScreen> {
  bool _showingTrash = false;
  HistorySnapshot? _history;
  List<Reminder> _trash = const [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    final history = await widget.coordinator.loadHistory();
    final trash = await widget.coordinator.loadTrash();
    if (!mounted) {
      return;
    }
    setState(() {
      _history = history;
      _trash = trash;
      _loading = false;
    });
  }

  Future<void> _moveToTrash(Reminder reminder) async {
    await widget.coordinator.deleteReminder(reminder.id);
    await _reload();
  }

  Future<void> _restore(Reminder reminder) async {
    await widget.coordinator.restoreReminder(reminder.id);
    await _reload();
  }

  Future<void> _purge(Reminder reminder) async {
    await widget.coordinator.permanentlyDeleteReminder(reminder.id);
    await _reload();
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
                    label: 'Trash (${_trash.length})',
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
    if (history == null ||
        (history.archivedOrCompletedReminders.isEmpty &&
            history.completedOccurrences.isEmpty)) {
      return Center(
        child: Text(
          'NO HISTORY YET',
          style: TooDooTheme.monoNumeric.copyWith(
            color: TooDooColors.textMuted,
          ),
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        for (final reminder in history.archivedOrCompletedReminders) ...[
          _HistoryRowCard(
            title: reminder.title,
            badge: reminder.state == ReminderState.archived
                ? 'ARCHIVED'
                : 'COMPLETED',
            badgeColor: reminder.state == ReminderState.archived
                ? TooDooColors.textMuted
                : accent,
            timestamp: formatDateTimeStamp(reminder.updatedAt),
            trailing: IconButton(
              key: Key('history_delete_${reminder.id}'),
              icon: const Icon(Icons.delete_outline, size: 18),
              color: TooDooColors.textMuted,
              onPressed: () => _moveToTrash(reminder),
            ),
          ),
          const SizedBox(height: 8),
        ],
        if (history.completedOccurrences.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text(
            'RECURRING OCCURRENCES',
            style: TooDooTheme.monoNumeric.copyWith(
              fontSize: 11,
              color: TooDooColors.textMuted,
              letterSpacing: 1.2,
            ),
          ),
          const SizedBox(height: 8),
          for (final occ in history.completedOccurrences) ...[
            _HistoryRowCard(
              title:
                  history.titlesByReminderId[occ.reminderId] ??
                  'Recurring Schedule',
              badge: occ.missedCount > 1
                  ? 'OCCURRENCE ×${occ.missedCount}'
                  : 'OCCURRENCE',
              badgeColor: accent,
              timestamp: formatDateTimeStamp(occ.resolvedAt ?? occ.firedAt),
            ),
            const SizedBox(height: 8),
          ],
        ],
      ],
    );
  }

  Widget _buildTrashList() {
    if (_trash.isEmpty) {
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
      itemCount: _trash.length,
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemBuilder: (_, index) {
        final reminder = _trash[index];
        final deletedAt = reminder.deletedAt ?? reminder.updatedAt;
        final daysLeft =
            7 - now.difference(deletedAt).inDays.clamp(0, 7);
        return Container(
          decoration: BoxDecoration(
            color: TooDooColors.surface,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: TooDooColors.border),
          ),
          padding: const EdgeInsets.all(14),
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
                    key: Key('trash_purge_${reminder.id}'),
                    onPressed: () => _purge(reminder),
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

class _HistoryRowCard extends StatelessWidget {
  const _HistoryRowCard({
    required this.title,
    required this.badge,
    required this.badgeColor,
    required this.timestamp,
    this.trailing,
  });

  final String title;
  final String badge;
  final Color badgeColor;
  final String timestamp;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: TooDooColors.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: TooDooColors.border),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    color: TooDooColors.textPrimary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Row(
                  children: [
                    Text(
                      badge,
                      style: TooDooTheme.monoNumeric.copyWith(
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        color: badgeColor,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Text(
                      timestamp,
                      style: TooDooTheme.monoNumeric.copyWith(
                        fontSize: 11,
                        color: TooDooColors.textMuted,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          ?trailing,
        ],
      ),
    );
  }
}
