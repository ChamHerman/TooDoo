import 'package:flutter/material.dart';

import '../domain/reminder.dart';
import '../domain/schedule_rule.dart';
import 'time_formatting.dart';
import 'toodoo_theme.dart';

/// Mutable form controls for configuring a [ScheduleRule] inside QuickCreateSheet.
class RecurringRuleFields extends StatelessWidget {
  const RecurringRuleFields({
    super.key,
    required this.intervalController,
    required this.intervalUnit,
    required this.anchorMode,
    required this.weekdaysMask,
    required this.activeHoursEnabled,
    required this.activeStartMinutes,
    required this.activeEndMinutes,
    required this.timezoneAnchor,
    required this.maxOccurrencesController,
    required this.endAt,
    required this.onUnitChanged,
    required this.onAnchorChanged,
    required this.onWeekdaysChanged,
    required this.onActiveHoursToggled,
    required this.onPickActiveStart,
    required this.onPickActiveEnd,
    required this.onTimezoneAnchorChanged,
    required this.onPickEndAt,
    required this.onClearEndAt,
    required this.onIntervalChanged,
  });

  final TextEditingController intervalController;
  final IntervalUnit intervalUnit;
  final AnchorMode anchorMode;
  final int weekdaysMask;
  final bool activeHoursEnabled;
  final int activeStartMinutes;
  final int activeEndMinutes;
  final TimezoneAnchor timezoneAnchor;
  final TextEditingController maxOccurrencesController;
  final DateTime? endAt;

  final ValueChanged<IntervalUnit> onUnitChanged;
  final ValueChanged<AnchorMode> onAnchorChanged;
  final ValueChanged<int> onWeekdaysChanged;
  final ValueChanged<bool> onActiveHoursToggled;
  final VoidCallback onPickActiveStart;
  final VoidCallback onPickActiveEnd;
  final ValueChanged<TimezoneAnchor> onTimezoneAnchorChanged;
  final VoidCallback onPickEndAt;
  final VoidCallback onClearEndAt;
  final VoidCallback onIntervalChanged;

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    final parsedInterval = int.tryParse(intervalController.text.trim()) ?? 0;
    final showShortWarning =
        intervalUnit == IntervalUnit.minutes &&
        parsedInterval > 0 &&
        parsedInterval < 5;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            SizedBox(
              width: 84,
              child: TextField(
                key: const Key('recurring_interval_value_field'),
                controller: intervalController,
                keyboardType: TextInputType.number,
                onChanged: (_) => onIntervalChanged(),
                decoration: const InputDecoration(labelText: 'Every'),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final unit in IntervalUnit.values)
                    _UnitChip(
                      label: unit.name.substring(0, unit == IntervalUnit.months ? 2 : 1).toUpperCase(),
                      selected: intervalUnit == unit,
                      accent: accent,
                      onTap: () => onUnitChanged(unit),
                    ),
                ],
              ),
            ),
          ],
        ),
        if (showShortWarning) ...[
          const SizedBox(height: 8),
          Container(
            key: const Key('short_interval_warning_banner'),
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: TooDooColors.urgencyCoral.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: TooDooColors.urgencyCoral),
            ),
            child: const Text(
              'Sub-5-minute intervals increase battery use and OS trigger load.',
              style: TextStyle(color: TooDooColors.textPrimary, fontSize: 12),
            ),
          ),
        ],
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: _OptionPill(
                label: 'Fixed Clock',
                selected: anchorMode == AnchorMode.fixedClock,
                accent: accent,
                onTap: () => onAnchorChanged(AnchorMode.fixedClock),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _OptionPill(
                label: 'After Completion',
                selected: anchorMode == AnchorMode.afterCompletion,
                accent: accent,
                onTap: () => onAnchorChanged(AnchorMode.afterCompletion),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            for (var i = 0; i < 7; i++)
              _WeekdayChip(
                label: const ['M', 'T', 'W', 'T', 'F', 'S', 'S'][i],
                selected: (weekdaysMask & (1 << i)) != 0,
                accent: accent,
                onTap: () => onWeekdaysChanged(weekdaysMask ^ (1 << i)),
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
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Column(
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text(
                    'Active Hours window',
                    style: TextStyle(color: TooDooColors.textPrimary),
                  ),
                  Switch(
                    value: activeHoursEnabled,
                    activeThumbColor: accent,
                    onChanged: onActiveHoursToggled,
                  ),
                ],
              ),
              if (activeHoursEnabled)
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: onPickActiveStart,
                        child: Text(_formatMinutes(activeStartMinutes)),
                      ),
                    ),
                    const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 8),
                      child: Text('to'),
                    ),
                    Expanded(
                      child: OutlinedButton(
                        onPressed: onPickActiveEnd,
                        child: Text(_formatMinutes(activeEndMinutes)),
                      ),
                    ),
                  ],
                ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: maxOccurrencesController,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: 'Max count (optional)',
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: OutlinedButton(
                onPressed: endAt == null ? onPickEndAt : onClearEndAt,
                style: OutlinedButton.styleFrom(
                  side: const BorderSide(color: TooDooColors.border),
                  foregroundColor: TooDooColors.textPrimary,
                ),
                child: Text(
                  endAt == null ? 'End Date' : formatDateTimeStamp(endAt!),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: _OptionPill(
                label: 'Wall Clock',
                selected: timezoneAnchor == TimezoneAnchor.wallClock,
                accent: accent,
                onTap: () => onTimezoneAnchorChanged(TimezoneAnchor.wallClock),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _OptionPill(
                label: 'UTC Instant',
                selected: timezoneAnchor == TimezoneAnchor.utcInstant,
                accent: accent,
                onTap: () => onTimezoneAnchorChanged(TimezoneAnchor.utcInstant),
              ),
            ),
          ],
        ),
      ],
    );
  }

  String _formatMinutes(int totalMinutes) {
    final h = (totalMinutes ~/ 60).toString().padLeft(2, '0');
    final m = (totalMinutes % 60).toString().padLeft(2, '0');
    return '$h:$m';
  }
}

class _UnitChip extends StatelessWidget {
  const _UnitChip({
    required this.label,
    required this.selected,
    required this.accent,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final Color accent;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(6),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: selected
              ? accent.withValues(alpha: 0.16)
              : TooDooColors.surfaceElevated,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: selected ? accent : TooDooColors.border),
        ),
        child: Text(
          label,
          style: TooDooTheme.monoNumeric.copyWith(
            fontSize: 12,
            color: selected ? accent : TooDooColors.textMuted,
          ),
        ),
      ),
    );
  }
}

class _WeekdayChip extends StatelessWidget {
  const _WeekdayChip({
    required this.label,
    required this.selected,
    required this.accent,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final Color accent;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(6),
      child: Container(
        width: 34,
        height: 32,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected
              ? accent.withValues(alpha: 0.18)
              : TooDooColors.surfaceElevated,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: selected ? accent : TooDooColors.border),
        ),
        child: Text(
          label,
          style: TooDooTheme.monoNumeric.copyWith(
            fontSize: 11,
            color: selected ? accent : TooDooColors.textMuted,
          ),
        ),
      ),
    );
  }
}

class _OptionPill extends StatelessWidget {
  const _OptionPill({
    required this.label,
    required this.selected,
    required this.accent,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final Color accent;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 8),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected
              ? accent.withValues(alpha: 0.16)
              : TooDooColors.surfaceElevated,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: selected ? accent : TooDooColors.border),
        ),
        child: Text(
          label,
          style: TooDooTheme.monoNumeric.copyWith(
            fontSize: 11,
            color: selected ? accent : TooDooColors.textMuted,
          ),
        ),
      ),
    );
  }
}
