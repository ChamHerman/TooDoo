import 'package:flutter/material.dart';

import '../domain/reminder.dart';
import 'time_formatting.dart';
import 'toodoo_theme.dart';

/// Unified combined Alarm Queue Card rendered when >= 2 Alarms overlap.
class UnifiedAlarmQueueCard extends StatelessWidget {
  const UnifiedAlarmQueueCard({
    super.key,
    required this.alarms,
    required this.onCompleteItem,
    required this.onSnooze15mItem,
    required this.onCompleteAll,
    required this.onSnoozeAll15m,
  });

  final List<Reminder> alarms;
  final ValueChanged<String> onCompleteItem;
  final ValueChanged<String> onSnooze15mItem;
  final VoidCallback onCompleteAll;
  final VoidCallback onSnoozeAll15m;

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    return Container(
      key: const Key('unified_alarm_queue_card'),
      decoration: BoxDecoration(
        color: TooDooColors.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: TooDooColors.urgencyCoral, width: 1.4),
      ),
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                'ALARM QUEUE (${alarms.length})',
                style: TooDooTheme.monoNumeric.copyWith(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 1.3,
                  color: TooDooColors.urgencyCoral,
                ),
              ),
              Text(
                formatDateTimeStamp(alarms.first.scheduledAt),
                style: TooDooTheme.monoNumeric.copyWith(
                  fontSize: 11,
                  color: TooDooColors.textMuted,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          for (final alarm in alarms) ...[
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: TooDooColors.surfaceElevated,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: TooDooColors.border),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      alarm.title,
                      style: const TextStyle(
                        color: TooDooColors.textPrimary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  TextButton(
                    key: Key('queue_snooze_15m_${alarm.id}'),
                    onPressed: () => onSnooze15mItem(alarm.id),
                    child: const Text('+15m'),
                  ),
                  FilledButton(
                    key: Key('queue_done_${alarm.id}'),
                    onPressed: () => onCompleteItem(alarm.id),
                    style: FilledButton.styleFrom(
                      backgroundColor: accent,
                      foregroundColor: TooDooColors.canvas,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                    ),
                    child: const Text('Done'),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 6),
          ],
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  key: const Key('alarm_queue_snooze_all_15m'),
                  onPressed: onSnoozeAll15m,
                  style: OutlinedButton.styleFrom(
                    side: const BorderSide(color: TooDooColors.border),
                    foregroundColor: TooDooColors.textPrimary,
                  ),
                  child: const Text('Snooze All +15m'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: FilledButton(
                  key: const Key('alarm_queue_done_all'),
                  onPressed: onCompleteAll,
                  style: FilledButton.styleFrom(
                    backgroundColor: TooDooColors.urgencyCoral,
                    foregroundColor: TooDooColors.canvas,
                  ),
                  child: const Text('Done All'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
