import 'package:flutter/material.dart';

import '../domain/reminder.dart';
import '../domain/schedule_rule.dart';
import 'retro_controls.dart';
import 'time_formatting.dart';
import 'toodoo_theme.dart';

/// Encapsulated mutable state for configuring a [ScheduleRule] in forms.
class RecurringFormDraft {
  RecurringFormDraft({
    required this.intervalText,
    this.intervalUnit = IntervalUnit.minutes,
    this.anchorMode = AnchorMode.fixedClock,
    this.weekdaysMask = WeekdayMask.all,
    this.activeHoursEnabled = false,
    this.activeStartMinutes = 8 * 60,
    this.activeEndMinutes = 22 * 60,
    this.timezoneAnchor = TimezoneAnchor.wallClock,
    this.maxOccurrencesText = '',
    this.endAt,
  });

  factory RecurringFormDraft.fromExisting(Reminder? existing) {
    final rule = existing?.scheduleRule;
    return RecurringFormDraft(
      intervalText: (rule?.intervalValue ?? 30).toString(),
      intervalUnit: rule?.intervalUnit ?? IntervalUnit.minutes,
      anchorMode: rule?.anchorMode ?? AnchorMode.fixedClock,
      weekdaysMask: rule?.weekdaysMask ?? WeekdayMask.all,
      activeHoursEnabled: rule?.hasActiveHours ?? false,
      activeStartMinutes: rule?.activeHoursStartMinutes ?? (8 * 60),
      activeEndMinutes: rule?.activeHoursEndMinutes ?? (22 * 60),
      timezoneAnchor: existing?.timezoneAnchor ?? TimezoneAnchor.wallClock,
      maxOccurrencesText: rule?.maxOccurrences?.toString() ?? '',
      endAt: rule?.endAt,
    );
  }

  String intervalText;
  IntervalUnit intervalUnit;
  AnchorMode anchorMode;
  int weekdaysMask;
  bool activeHoursEnabled;
  int activeStartMinutes;
  int activeEndMinutes;
  TimezoneAnchor timezoneAnchor;
  String maxOccurrencesText;
  DateTime? endAt;

  /// Parses and validates a [ScheduleRule], throwing [ArgumentError] on invalid input.
  ScheduleRule buildValidatedRule() {
    final intervalValue = int.tryParse(intervalText.trim());
    if (intervalValue == null || intervalValue < 1) {
      throw ArgumentError('Interval must be at least 1');
    }
    final maxRaw = maxOccurrencesText.trim();
    final maxOccurrences = maxRaw.isEmpty ? null : int.tryParse(maxRaw);
    if (maxRaw.isNotEmpty && (maxOccurrences == null || maxOccurrences < 1)) {
      throw ArgumentError('Max count must be at least 1');
    }
    final rule = ScheduleRule(
      intervalValue: intervalValue,
      intervalUnit: intervalUnit,
      anchorMode: anchorMode,
      activeHoursStartMinutes: activeHoursEnabled ? activeStartMinutes : null,
      activeHoursEndMinutes: activeHoursEnabled ? activeEndMinutes : null,
      weekdaysMask: weekdaysMask,
      endAt: endAt,
      maxOccurrences: maxOccurrences,
    );
    ScheduleCalculator.validateRule(rule);
    return rule;
  }
}

/// Form controls for configuring a [ScheduleRule] inside QuickCreateSheet.
class RecurringRuleFields extends StatelessWidget {
  const RecurringRuleFields({
    super.key,
    required this.draft,
    required this.intervalController,
    required this.maxOccurrencesController,
    required this.onChanged,
    required this.onPickActiveStart,
    required this.onPickActiveEnd,
    required this.onPickEndAt,
  });

  final RecurringFormDraft draft;
  final TextEditingController intervalController;
  final TextEditingController maxOccurrencesController;
  final VoidCallback onChanged;
  final VoidCallback onPickActiveStart;
  final VoidCallback onPickActiveEnd;
  final VoidCallback onPickEndAt;

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    final parsedInterval = int.tryParse(intervalController.text.trim()) ?? 0;
    final showShortWarning =
        draft.intervalUnit == IntervalUnit.minutes &&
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
                onChanged: (value) {
                  draft.intervalText = value;
                  onChanged();
                },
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
                    RetroTogglePill(
                      key: Key('interval_unit_${unit.storageKey}'),
                      label: unit.shortCode,
                      selected: draft.intervalUnit == unit,
                      activeColor: accent,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      onTap: () {
                        draft.intervalUnit = unit;
                        onChanged();
                      },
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
              child: RetroTogglePill(
                label: 'Fixed Clock',
                selected: draft.anchorMode == AnchorMode.fixedClock,
                activeColor: accent,
                fontSize: 11,
                onTap: () {
                  draft.anchorMode = AnchorMode.fixedClock;
                  onChanged();
                },
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: RetroTogglePill(
                label: 'After Completion',
                selected: draft.anchorMode == AnchorMode.afterCompletion,
                activeColor: accent,
                fontSize: 11,
                onTap: () {
                  draft.anchorMode = AnchorMode.afterCompletion;
                  onChanged();
                },
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            for (var i = 0; i < 7; i++)
              RetroTogglePill(
                label: const ['M', 'T', 'W', 'T', 'F', 'S', 'S'][i],
                selected: (draft.weekdaysMask & (1 << i)) != 0,
                activeColor: accent,
                fixedWidth: 34,
                padding: const EdgeInsets.symmetric(vertical: 6),
                fontSize: 11,
                onTap: () {
                  draft.weekdaysMask ^= (1 << i);
                  onChanged();
                },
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
                    value: draft.activeHoursEnabled,
                    activeThumbColor: accent,
                    onChanged: (value) {
                      draft.activeHoursEnabled = value;
                      onChanged();
                    },
                  ),
                ],
              ),
              if (draft.activeHoursEnabled)
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: onPickActiveStart,
                        child: Text(
                          formatMinutesOfDay(draft.activeStartMinutes),
                        ),
                      ),
                    ),
                    const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 8),
                      child: Text('to'),
                    ),
                    Expanded(
                      child: OutlinedButton(
                        onPressed: onPickActiveEnd,
                        child: Text(formatMinutesOfDay(draft.activeEndMinutes)),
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
                onChanged: (value) => draft.maxOccurrencesText = value,
                decoration: const InputDecoration(
                  labelText: 'Max count (optional)',
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: OutlinedButton(
                onPressed: draft.endAt == null
                    ? onPickEndAt
                    : () {
                        draft.endAt = null;
                        onChanged();
                      },
                style: OutlinedButton.styleFrom(
                  side: const BorderSide(color: TooDooColors.border),
                  foregroundColor: TooDooColors.textPrimary,
                ),
                child: Text(
                  draft.endAt == null
                      ? 'End Date'
                      : formatDateTimeStamp(draft.endAt!),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: RetroTogglePill(
                label: 'Wall Clock',
                selected: draft.timezoneAnchor == TimezoneAnchor.wallClock,
                activeColor: accent,
                fontSize: 11,
                onTap: () {
                  draft.timezoneAnchor = TimezoneAnchor.wallClock;
                  onChanged();
                },
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: RetroTogglePill(
                label: 'UTC Instant',
                selected: draft.timezoneAnchor == TimezoneAnchor.utcInstant,
                activeColor: accent,
                fontSize: 11,
                onTap: () {
                  draft.timezoneAnchor = TimezoneAnchor.utcInstant;
                  onChanged();
                },
              ),
            ),
          ],
        ),
      ],
    );
  }
}
