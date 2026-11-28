import 'package:flutter/material.dart';

import '../application/reminder_coordinator.dart';
import '../domain/quiet_hours.dart';
import '../domain/schedule_rule.dart';
import 'retro_controls.dart';
import 'time_formatting.dart';
import 'toodoo_theme.dart';

/// Interactive bottom sheet for configuring global [QuietHoursConfig].
class QuietHoursSheet extends StatefulWidget {
  const QuietHoursSheet({super.key, required this.coordinator});

  final ReminderCoordinator coordinator;

  @override
  State<QuietHoursSheet> createState() => _QuietHoursSheetState();
}

class _QuietHoursSheetState extends State<QuietHoursSheet> {
  late QuietHoursConfig _config;

  @override
  void initState() {
    super.initState();
    _config = widget.coordinator.quietHours;
  }

  Future<void> _pickMinutes(bool isStart) async {
    final current = isStart ? _config.startMinutes : _config.endMinutes;
    final minutes = await pickMinutesOfDay(context, current);
    if (minutes == null || !mounted) {
      return;
    }
    setState(() {
      _config = isStart
          ? _config.copyWith(startMinutes: minutes)
          : _config.copyWith(endMinutes: minutes);
    });
  }

  Future<void> _save() async {
    await widget.coordinator.updateQuietHours(_config);
    if (mounted) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    return Container(
      decoration: const BoxDecoration(
        color: TooDooColors.surface,
        border: Border(top: BorderSide(color: TooDooColors.border)),
        borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
      ),
      padding: const EdgeInsets.all(16),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'QUIET HOURS',
              style: TooDooTheme.monoNumeric.copyWith(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                letterSpacing: 1.2,
                color: accent,
              ),
            ),
            const SizedBox(height: 12),
            RetroSwitchCard(
              switchKey: const Key('quiet_hours_enabled_switch'),
              label: 'Enable Quiet Hours',
              value: _config.enabled,
              activeColor: accent,
              onChanged: (v) =>
                  setState(() => _config = _config.copyWith(enabled: v)),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    key: const Key('quiet_hours_start_button'),
                    onPressed: () => _pickMinutes(true),
                    child: Text(
                      'Start ${formatMinutesOfDay(_config.startMinutes)}',
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton(
                    key: const Key('quiet_hours_end_button'),
                    onPressed: () => _pickMinutes(false),
                    child: Text(
                      'End ${formatMinutesOfDay(_config.endMinutes)}',
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Text(
              'ALARMS DURING QUIET HOURS',
              style: TooDooTheme.monoNumeric.copyWith(
                fontSize: 11,
                color: TooDooColors.textMuted,
              ),
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: RetroTogglePill(
                    label: 'Silent Notice',
                    selected:
                        _config.alarmBehavior ==
                        QuietAlarmBehavior.downgradeToSilent,
                    activeColor: accent,
                    fontSize: 11,
                    onTap: () => setState(
                      () => _config = _config.copyWith(
                        alarmBehavior: QuietAlarmBehavior.downgradeToSilent,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: RetroTogglePill(
                    label: 'Ring Normally',
                    selected:
                        _config.alarmBehavior ==
                        QuietAlarmBehavior.ringNormally,
                    activeColor: TooDooColors.urgencyCoral,
                    fontSize: 11,
                    onTap: () => setState(
                      () => _config = _config.copyWith(
                        alarmBehavior: QuietAlarmBehavior.ringNormally,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Text(
              'NORMAL & FOLLOW-UP NAGS',
              style: TooDooTheme.monoNumeric.copyWith(
                fontSize: 11,
                color: TooDooColors.textMuted,
              ),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                RetroTogglePill(
                  label: 'Post Silent + Pause Nags',
                  selected:
                      _config.normalAndNagBehavior ==
                      QuietNormalAndNagBehavior.postSilentlyAndPauseNags,
                  activeColor: accent,
                  fontSize: 11,
                  onTap: () => setState(
                    () => _config = _config.copyWith(
                      normalAndNagBehavior:
                          QuietNormalAndNagBehavior.postSilentlyAndPauseNags,
                    ),
                  ),
                ),
                RetroTogglePill(
                  label: 'Defer to End',
                  selected:
                      _config.normalAndNagBehavior ==
                      QuietNormalAndNagBehavior.deferToEnd,
                  activeColor: accent,
                  fontSize: 11,
                  onTap: () => setState(
                    () => _config = _config.copyWith(
                      normalAndNagBehavior:
                          QuietNormalAndNagBehavior.deferToEnd,
                    ),
                  ),
                ),
                RetroTogglePill(
                  label: 'Skip',
                  selected:
                      _config.normalAndNagBehavior ==
                      QuietNormalAndNagBehavior.skip,
                  activeColor: accent,
                  fontSize: 11,
                  onTap: () => setState(
                    () => _config = _config.copyWith(
                      normalAndNagBehavior: QuietNormalAndNagBehavior.skip,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            FilledButton(
              key: const Key('quiet_hours_save_button'),
              onPressed: _save,
              style: FilledButton.styleFrom(
                backgroundColor: accent,
                foregroundColor: TooDooColors.canvas,
                padding: const EdgeInsets.symmetric(vertical: 14),
              ),
              child: const Text('Save Quiet Hours'),
            ),
          ],
        ),
      ),
    );
  }
}
