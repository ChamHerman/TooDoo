import 'package:flutter/material.dart';

import '../application/reminder_coordinator.dart';
import '../domain/assistant_models.dart';
import '../domain/offline_quick_parser.dart';
import '../domain/reminder.dart';
import '../domain/schedule_rule.dart';
import 'retro_controls.dart';
import 'time_formatting.dart';
import 'toodoo_theme.dart';

/// Typed navigation result returned when closing [AssistantSheet].
class AssistantSheetResult {
  const AssistantSheetResult.confirmed(Reminder this.savedReminder)
    : draftToEdit = null;

  const AssistantSheetResult.editInSheet(
    AssistantReminderDraft this.draftToEdit,
  ) : savedReminder = null;

  final Reminder? savedReminder;
  final AssistantReminderDraft? draftToEdit;
}

/// Bottom sheet providing Assistant prompt editing, offline Quick-Parser
/// previewing, and the mandatory 1-tap Confirmation Card before SQLite writes.
class AssistantSheet extends StatefulWidget {
  const AssistantSheet({super.key, required this.coordinator});

  final ReminderCoordinator coordinator;

  @override
  State<AssistantSheet> createState() => _AssistantSheetState();
}

class _AssistantSheetState extends State<AssistantSheet> {
  final TextEditingController _promptController = TextEditingController();
  AssistantReminderDraft? _draft;
  bool _stickyManuallyToggled = false;
  String? _statusNote;
  bool _saving = false;

  @override
  void dispose() {
    _promptController.dispose();
    super.dispose();
  }

  void _onPromptChanged(String value) {
    final currentDraft = _draft;
    if (currentDraft == null) {
      return;
    }
    final normalized = value.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (normalized != currentDraft.sourceTranscript) {
      setState(() {
        _draft = null;
        _stickyManuallyToggled = false;
        _statusNote = null;
      });
    }
  }

  void _parseCurrentInput() {
    final result = OfflineQuickParser.parse(
      _promptController.text,
      now: widget.coordinator.currentTime,
      defaults: widget.coordinator.preferences,
    );
    setState(() {
      _draft = result.draft;
      _stickyManuallyToggled = result.draft?.hasExplicitSticky ?? false;
      _statusNote = result.hint;
    });
  }

  void _handleRefineWithAi() {
    final quick = OfflineQuickParser.parse(
      _promptController.text,
      now: widget.coordinator.currentTime,
      defaults: widget.coordinator.preferences,
    );
    if (quick.draft != null) {
      setState(() {
        _draft = quick.draft;
        _stickyManuallyToggled = quick.draft!.hasExplicitSticky;
        _statusNote = null;
      });
      return;
    }
    setState(() {
      _statusNote = 'BYOK AI refinement activates once configured in Settings; use offline shortcuts like "in 20m", "every 2h", "at 8pm", or "tomorrow".';
    });
  }

  Future<void> _confirmDraft() async {
    final draft = _draft;
    if (draft == null || _saving) {
      return;
    }
    setState(() {
      _saving = true;
      _statusNote = null;
    });
    try {
      final saved = await widget.coordinator.confirmAssistantDraft(draft);
      if (!mounted) return;
      Navigator.of(context).pop(AssistantSheetResult.confirmed(saved));
    } on ArgumentError catch (err) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _statusNote = err.message?.toString() ?? 'Check draft time and title';
      });
    } on Object catch (err) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _statusNote = 'Could not save Reminder: $err';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;

    return Container(
      key: const Key('assistant_sheet'),
      decoration: const BoxDecoration(
        color: TooDooColors.surface,
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        border: Border(top: BorderSide(color: TooDooColors.border)),
      ),
      padding: EdgeInsets.fromLTRB(16, 16, 16, 16 + bottomInset),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Text(
                  'ASSISTANT',
                  style: TooDooTheme.monoNumeric.copyWith(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 1.5,
                    color: accent,
                  ),
                ),
                const Spacer(),
                Text(
                  'Offline Quick-Parser',
                  style: TooDooTheme.monoNumeric.copyWith(
                    fontSize: 11,
                    color: TooDooColors.textMuted,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            TextField(
              key: const Key('assistant_prompt_field'),
              controller: _promptController,
              maxLines: 3,
              minLines: 1,
              textInputAction: TextInputAction.done,
              onChanged: _onPromptChanged,
              onSubmitted: (_) => _parseCurrentInput(),
              decoration: const InputDecoration(
                labelText: 'Describe a Reminder or shortcut',
                hintText: 'e.g. "pay fees in 20m", "stretch every 2h", "call mom tomorrow"',
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: FilledButton(
                    key: const Key('assistant_parse_button'),
                    onPressed: _saving ? null : _parseCurrentInput,
                    child: const Text('Preview'),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton(
                  key: const Key('assistant_refine_ai_button'),
                  onPressed: _saving ? null : _handleRefineWithAi,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: TooDooColors.textPrimary,
                    side: const BorderSide(color: TooDooColors.border),
                  ),
                  child: const Text('Refine with AI'),
                ),
              ],
            ),
            if (_statusNote != null) ...[
              const SizedBox(height: 10),
              Text(
                _statusNote!,
                key: const Key('assistant_status_note'),
                style: const TextStyle(
                  fontSize: 12,
                  color: TooDooColors.textMuted,
                ),
              ),
            ],
            if (_draft != null) ...[
              const SizedBox(height: 12),
              _ConfirmationCard(
                draft: _draft!,
                accent: accent,
                saving: _saving,
                onSelectAlertMode: (mode) {
                  setState(() {
                    _draft = _draft!.withAlertMode(
                      mode,
                      widget.coordinator.preferences,
                      preserveSticky: _stickyManuallyToggled,
                    );
                  });
                },
                onToggleSticky: () {
                  setState(() {
                    _stickyManuallyToggled = true;
                    _draft = _draft!.copyWith(
                      sticky: !_draft!.sticky,
                      hasExplicitSticky: true,
                    );
                  });
                },
                onConfirm: _confirmDraft,
                onEditInSheet: () =>
                    Navigator.of(context)
                        .pop(AssistantSheetResult.editInSheet(_draft!)),
                onCancel: () => setState(() {
                  _draft = null;
                  _stickyManuallyToggled = false;
                  _statusNote =
                      'Draft canceled. Edit prompt and preview again.';
                }),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _ConfirmationCard extends StatelessWidget {
  const _ConfirmationCard({
    required this.draft,
    required this.accent,
    required this.saving,
    required this.onSelectAlertMode,
    required this.onToggleSticky,
    required this.onConfirm,
    required this.onEditInSheet,
    required this.onCancel,
  });

  final AssistantReminderDraft draft;
  final Color accent;
  final bool saving;
  final ValueChanged<AlertMode> onSelectAlertMode;
  final VoidCallback onToggleSticky;
  final VoidCallback onConfirm;
  final VoidCallback onEditInSheet;
  final VoidCallback onCancel;

  String _describeSchedule() {
    switch (draft.kind) {
      case ReminderKind.countdown:
        final parts = draft.countdownDisplayParts();
        final unitLabel = parts.usesHours ? 'h' : 'm';
        final fireLabel = draft.triggerAt != null
            ? ' · ${formatDateTimeStamp(draft.triggerAt!)}'
            : '';
        return 'Countdown · In ${parts.value}$unitLabel$fireLabel';
      case ReminderKind.recurring:
        final rule = draft.scheduleRule;
        final unitLabel = switch (rule?.intervalUnit) {
          IntervalUnit.hours => 'h',
          IntervalUnit.days => 'd',
          _ => 'm',
        };
        return 'Recurring Schedule · Every ${rule?.intervalValue ?? 1}$unitLabel · Fixed Clock';
      case ReminderKind.oneShotDatetime:
        final when = draft.triggerAt != null
            ? formatDateTimeStamp(draft.triggerAt!)
            : 'Scheduled';
        return 'Reminder · $when';
    }
  }

  @override
  Widget build(BuildContext context) {
    return RetroSurfaceCard(
      key: const Key('assistant_confirmation_card'),
      borderColor: accent.withValues(alpha: 0.7),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                'CONFIRMATION CARD',
                style: TooDooTheme.monoNumeric.copyWith(
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 1.2,
                  color: accent,
                ),
              ),
              const Spacer(),
              Text(
                draft.sticky ? 'Sticky' : 'Dismissible',
                style: TooDooTheme.monoNumeric.copyWith(
                  fontSize: 10,
                  color: TooDooColors.textMuted,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            draft.title,
            style: const TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w600,
              color: TooDooColors.textPrimary,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            _describeSchedule(),
            style: TooDooTheme.monoNumeric.copyWith(
              fontSize: 11,
              color: TooDooColors.textMuted,
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: RetroTogglePill(
                  key: const Key('confirmation_mode_normal'),
                  label: 'Normal',
                  selected: draft.alertMode == AlertMode.normal,
                  activeColor: accent,
                  fontSize: 11,
                  onTap: () => onSelectAlertMode(AlertMode.normal),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: RetroTogglePill(
                  key: const Key('confirmation_mode_alarm'),
                  label: 'Alarm',
                  selected: draft.alertMode == AlertMode.alarm,
                  activeColor: TooDooColors.urgencyCoral,
                  fontSize: 11,
                  onTap: () => onSelectAlertMode(AlertMode.alarm),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: RetroTogglePill(
                  key: const Key('confirmation_sticky_toggle'),
                  label: 'Sticky',
                  selected: draft.sticky,
                  activeColor: accent,
                  fontSize: 11,
                  onTap: onToggleSticky,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              TextButton(
                key: const Key('confirmation_cancel_button'),
                onPressed: saving ? null : onCancel,
                child: const Text('Cancel'),
              ),
              const Spacer(),
              OutlinedButton(
                key: const Key('confirmation_edit_sheet_button'),
                onPressed: saving ? null : onEditInSheet,
                style: OutlinedButton.styleFrom(
                  foregroundColor: TooDooColors.textPrimary,
                  side: const BorderSide(color: TooDooColors.border),
                ),
                child: const Text('Edit in Sheet'),
              ),
              const SizedBox(width: 8),
              FilledButton(
                key: const Key('confirmation_confirm_button'),
                onPressed: saving ? null : onConfirm,
                child: Text(saving ? 'Saving...' : 'Confirm'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
