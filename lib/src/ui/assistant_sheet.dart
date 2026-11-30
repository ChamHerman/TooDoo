import 'dart:async';

import 'package:flutter/material.dart';

import '../application/reminder_coordinator.dart';
import '../domain/assistant_models.dart';
import '../domain/offline_quick_parser.dart';
import '../domain/reminder.dart';
import '../domain/schedule_rule.dart';
import '../domain/scoped_assistant.dart';
import '../domain/speech_contracts.dart';
import 'retro_controls.dart';
import 'time_formatting.dart';
import 'toodoo_theme.dart';

/// Shared state label helper aligned with GLOSSARY.md capitalization.
String _formatStateLabel(ReminderState state) {
  switch (state) {
    case ReminderState.scheduled:
      return 'Scheduled';
    case ReminderState.due:
      return 'Due';
    case ReminderState.snoozed:
      return 'Snoozed';
    case ReminderState.completed:
      return 'Completed';
    case ReminderState.archived:
      return 'Archived';
    case ReminderState.deleted:
      return 'Deleted';
  }
}

/// Typed navigation result returned when closing [AssistantSheet].
class AssistantSheetResult {
  const AssistantSheetResult.confirmed(Reminder this.savedReminder)
    : draftToEdit = null,
      existingToEdit = null,
      actionSummary = null;

  const AssistantSheetResult.actionCompleted(String this.actionSummary)
    : savedReminder = null,
      draftToEdit = null,
      existingToEdit = null;

  const AssistantSheetResult.editInSheet(
    AssistantReminderDraft this.draftToEdit,
  ) : savedReminder = null,
      existingToEdit = null,
      actionSummary = null;

  const AssistantSheetResult.editExisting(
    Reminder this.existingToEdit, {
    AssistantReminderDraft? overlayDraft,
  }) : savedReminder = null,
       draftToEdit = overlayDraft,
       actionSummary = null;

  final Reminder? savedReminder;
  final AssistantReminderDraft? draftToEdit;
  final Reminder? existingToEdit;
  final String? actionSummary;
}

/// Bottom sheet providing on-device STT dictation, Offline Quick-Parser,
/// scoped BYOK AI refinement/queries/clarification, and mandatory 1-tap
/// Confirmation Card gating before any SQLite write.
class AssistantSheet extends StatefulWidget {
  const AssistantSheet({super.key, required this.coordinator});

  final ReminderCoordinator coordinator;

  @override
  State<AssistantSheet> createState() => _AssistantSheetState();
}

class _AssistantSheetState extends State<AssistantSheet> {
  final TextEditingController _promptController = TextEditingController();
  final List<AssistantHistoryMessage> _conversationHistory = [];
  StreamSubscription<SpeechEvent>? _speechSubscription;
  SpeechStatus _speechStatus = SpeechStatus.idle;
  String? _speechMessage;
  bool _micActionInFlight = false;
  bool _acceptingSpeechTranscripts = false;
  int _speechEventSeq = 0;
  int _aiRequestSeq = 0;

  String _baseAiPrompt = '';
  AssistantPendingAction? _pendingAction;
  AssistantQuerySummary? _querySummary;
  AssistantClarificationPrompt? _clarification;
  AssistantReminderDraft? _manualHandoffDraft;
  int _clarificationTurnsUsed = 0;
  bool _stickyManuallyToggled = false;
  String? _statusNote;
  bool _thinking = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _speechSubscription = widget.coordinator.speechBridge.events.listen(
      _onSpeechEvent,
    );
  }

  @override
  void dispose() {
    _speechSubscription?.cancel();
    if (_speechStatus == SpeechStatus.listening) {
      unawaited(widget.coordinator.speechBridge.stopListening());
    }
    _promptController.dispose();
    super.dispose();
  }

  void _stopListeningIfActive() {
    if (_speechStatus == SpeechStatus.listening ||
        _acceptingSpeechTranscripts) {
      _acceptingSpeechTranscripts = false;
      if (_speechStatus == SpeechStatus.listening) {
        _speechStatus = SpeechStatus.idle;
        unawaited(widget.coordinator.speechBridge.stopListening());
      }
    }
  }

  void _onSpeechEvent(SpeechEvent event) {
    _speechEventSeq += 1;
    if (!mounted) {
      return;
    }
    setState(() {
      if (event.status == SpeechStatus.listening && !_thinking && !_saving) {
        _acceptingSpeechTranscripts = true;
      }
      _speechStatus = event.status == SpeechStatus.permissionPending
          ? SpeechStatus.idle
          : event.status;
      _speechMessage = event.message;
      final incoming = event.transcript.trim();
      if (incoming.isNotEmpty &&
          _acceptingSpeechTranscripts &&
          !_thinking &&
          !_saving) {
        _promptController.value = TextEditingValue(
          text: incoming,
          selection: TextSelection.collapsed(offset: incoming.length),
        );
        _invalidateStaleResultsForPrompt(incoming);
        if (event.isFinal) {
          _statusNote = null;
          _acceptingSpeechTranscripts = false;
        }
      } else if (event.status == SpeechStatus.idle &&
          event.message != null &&
          event.message!.isNotEmpty &&
          !_thinking &&
          !_saving) {
        _statusNote = event.message;
      }
    });
  }

  void _invalidateStaleResultsForPrompt(String rawPrompt) {
    final normalized = rawPrompt.trim().replaceAll(RegExp(r'\s+'), ' ');
    final pending = _pendingAction;
    if (pending != null && normalized != pending.sourcePrompt) {
      _pendingAction = null;
      _stickyManuallyToggled = false;
    }
    _querySummary = null;
    _clarification = null;
    _manualHandoffDraft = null;
  }

  Future<void> _toggleMicrophone() async {
    if (_saving || _thinking || _micActionInFlight) {
      return;
    }
    _micActionInFlight = true;
    try {
      final speechBridge = widget.coordinator.speechBridge;
      if (_speechStatus == SpeechStatus.listening) {
        _acceptingSpeechTranscripts = false;
        await speechBridge.stopListening();
        if (!mounted) {
          return;
        }
        setState(() {
          _speechStatus = SpeechStatus.idle;
        });
        return;
      }

      _acceptingSpeechTranscripts = true;
      final seqBeforeStart = _speechEventSeq;
      final status = await speechBridge.startListening();
      if (!mounted) {
        return;
      }
      final eventArrivedDuringStart = _speechEventSeq > seqBeforeStart;
      setState(() {
        if (!eventArrivedDuringStart ||
            status == SpeechStatus.offlinePackMissing ||
            status == SpeechStatus.permissionDenied ||
            status == SpeechStatus.error) {
          _speechStatus = status == SpeechStatus.permissionPending
              ? SpeechStatus.idle
              : status;
        }
        if (_speechStatus == SpeechStatus.listening) {
          _speechMessage = null;
          _statusNote = null;
        } else {
          _acceptingSpeechTranscripts = false;
        }
      });
    } finally {
      _micActionInFlight = false;
    }
  }

  void _onPromptChanged(String value) {
    _aiRequestSeq += 1;
    final wasListening = _speechStatus == SpeechStatus.listening;
    _stopListeningIfActive();
    final normalized = value.trim().replaceAll(RegExp(r'\s+'), ' ');
    final hasActiveResult =
        _pendingAction != null ||
        _querySummary != null ||
        _clarification != null ||
        _manualHandoffDraft != null ||
        _thinking;
    final clearAction =
        _pendingAction != null && normalized != _pendingAction!.sourcePrompt;
    if (wasListening || hasActiveResult || clearAction) {
      setState(() {
        _thinking = false;
        _invalidateStaleResultsForPrompt(value);
        _statusNote = null;
      });
    }
  }

  bool get _hasUsableAiBackend =>
      widget.coordinator.byokConfig.isConfigured ||
      widget.coordinator.hostedProxyConfig.isUsable;

  Future<void> _parseCurrentInput() async {
    if (_saving || _thinking) {
      return;
    }
    _stopListeningIfActive();
    final result = OfflineQuickParser.parse(
      _promptController.text,
      now: widget.coordinator.currentTime,
      defaults: widget.coordinator.preferences,
    );
    if (result.draft != null) {
      setState(() {
        _pendingAction = AssistantPendingAction.createDraft(result.draft!);
        _querySummary = null;
        _clarification = null;
        _manualHandoffDraft = null;
        _stickyManuallyToggled = result.draft!.hasExplicitSticky;
        _statusNote = null;
      });
      return;
    }

    if (_hasUsableAiBackend && _promptController.text.trim().isNotEmpty) {
      await _runAiTurn(_promptController.text);
      return;
    }

    setState(() {
      _pendingAction = null;
      _querySummary = null;
      _clarification = null;
      _manualHandoffDraft = null;
      _stickyManuallyToggled = false;
      _statusNote = 'No AI backend enabled. Use offline shortcuts ("in 20m", "every 2h", "at 8pm", "tomorrow"), tap + to add manually, or set up BYOK in Settings.';
    });
  }

  Future<void> _handleRefineWithAi() async {
    if (_saving || _thinking) {
      return;
    }
    _stopListeningIfActive();
    if (_hasUsableAiBackend) {
      await _runAiTurn(_promptController.text);
      return;
    }

    final quick = OfflineQuickParser.parse(
      _promptController.text,
      now: widget.coordinator.currentTime,
      defaults: widget.coordinator.preferences,
    );
    if (quick.draft != null) {
      setState(() {
        _pendingAction = AssistantPendingAction.createDraft(quick.draft!);
        _querySummary = null;
        _clarification = null;
        _manualHandoffDraft = null;
        _stickyManuallyToggled = quick.draft!.hasExplicitSticky;
        _statusNote = null;
      });
      return;
    }
    setState(() {
      _statusNote = 'No AI backend enabled. Use offline shortcuts ("in 20m", "every 2h", "at 8pm", "tomorrow"), tap + to add manually, or set up BYOK in Settings.';
    });
  }

  Future<void> _selectClarificationChip(String chip) async {
    if (_thinking || _saving) {
      return;
    }
    _stopListeningIfActive();
    final activeQuestion = _clarification?.question;
    final pendingHistory = List<AssistantHistoryMessage>.from(
      _conversationHistory,
    );
    if (activeQuestion != null) {
      pendingHistory.add(
        AssistantHistoryMessage(role: 'assistant', content: activeQuestion),
      );
    }
    pendingHistory.add(AssistantHistoryMessage(role: 'user', content: chip));
    final nextTurns = _clarificationTurnsUsed + 1;
    final cleanBase = _baseAiPrompt.isNotEmpty
        ? _baseAiPrompt
        : _promptController.text.trim();
    await _runAiTurn(
      cleanBase,
      fromClarificationChip: true,
      nextHistory: pendingHistory,
      nextClarificationTurnsUsed: nextTurns,
      followUpReply: chip,
    );
  }

  Future<void> _runAiTurn(
    String promptText, {
    bool fromClarificationChip = false,
    List<AssistantHistoryMessage>? nextHistory,
    int? nextClarificationTurnsUsed,
    String? followUpReply,
  }) async {
    if (_thinking || _saving) {
      return;
    }
    _stopListeningIfActive();
    final requestSeq = ++_aiRequestSeq;
    final cleanBase = fromClarificationChip
        ? _baseAiPrompt
        : promptText.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (!fromClarificationChip) {
      _baseAiPrompt = cleanBase;
      _conversationHistory.clear();
      _clarificationTurnsUsed = 0;
    }
    final requestHistory =
        nextHistory ?? List.unmodifiable(_conversationHistory);
    final requestTurns = nextClarificationTurnsUsed ?? _clarificationTurnsUsed;
    final wirePrompt = followUpReply != null && followUpReply.isNotEmpty
        ? '$cleanBase | Clarification: $followUpReply'
        : cleanBase;

    setState(() {
      _thinking = true;
      _statusNote = null;
      _pendingAction = null;
      _querySummary = null;
      _clarification = null;
      _manualHandoffDraft = null;
    });

    try {
      final outcome = await widget.coordinator.submitAiAssistantPrompt(
        prompt: wirePrompt,
        history: requestHistory,
        clarificationTurnsUsed: requestTurns,
      );
      if (!mounted || _aiRequestSeq != requestSeq) {
        return;
      }

      // Commit clarification turn + history only if the network turn succeeded cleanly.
      if (fromClarificationChip && outcome.errorMessage == null) {
        _conversationHistory
          ..clear()
          ..addAll(requestHistory);
        _clarificationTurnsUsed = requestTurns;
      } else if (outcome.manualHandoffRequired) {
        _conversationHistory
          ..clear()
          ..addAll(requestHistory);
        _clarificationTurnsUsed = requestTurns;
      }

      setState(() {
        _thinking = false;
        if (outcome.pendingAction != null) {
          final action = outcome.pendingAction!;
          _pendingAction = action.isCreate && action.createDraft != null
              ? action.withCreateDraft(
                  action.createDraft!.copyWith(
                    sourceTranscript: _promptController.text.trim().replaceAll(
                      RegExp(r'\s+'),
                      ' ',
                    ),
                  ),
                )
              : action;
          _stickyManuallyToggled =
              _pendingAction?.createDraft?.hasExplicitSticky ?? false;
        } else {
          _pendingAction = null;
          _stickyManuallyToggled = false;
        }
        _querySummary = outcome.querySummary;
        _clarification = outcome.clarification;
        _manualHandoffDraft = outcome.manualHandoffRequired
            ? outcome.manualHandoffDraft?.copyWith(
                title: _baseAiPrompt.isNotEmpty
                    ? _baseAiPrompt
                    : outcome.manualHandoffDraft?.title,
              )
            : null;
        _statusNote = outcome.errorMessage;
      });
    } finally {
      if (mounted && _aiRequestSeq == requestSeq && _thinking) {
        setState(() => _thinking = false);
      }
    }
  }

  Future<void> _confirmPendingAction() async {
    final action = _pendingAction;
    if (action == null || _saving || _thinking) {
      return;
    }
    setState(() {
      _saving = true;
      _statusNote = null;
    });
    try {
      final results = await widget.coordinator.executeConfirmedAssistantAction(
        action,
      );
      if (!mounted) return;
      if (action.isCreate && results.isNotEmpty) {
        Navigator.of(context)
            .pop(AssistantSheetResult.confirmed(results.first));
      } else {
        Navigator.of(
          context,
        ).pop(AssistantSheetResult.actionCompleted(action.describeHeadline()));
      }
    } on ArgumentError catch (err) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _statusNote = err.message?.toString() ?? 'Check draft time and title';
      });
    } on StateError catch (err) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _statusNote = err.message;
      });
    } on Object catch (err) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _statusNote = 'Could not apply action: $err';
      });
    }
  }

  void _openEditInSheetForAction(AssistantPendingAction action) {
    if (action.isCreate && action.createDraft != null) {
      Navigator.of(context)
          .pop(AssistantSheetResult.editInSheet(action.createDraft!));
      return;
    }
    if (action.targets.length == 1) {
      final target = action.targets.single;
      final overlayDraft = action.toEditOverlayDraft(
        widget.coordinator.preferences,
      );
      Navigator.of(context).pop(
        AssistantSheetResult.editExisting(target, overlayDraft: overlayDraft),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;

    return ListenableBuilder(
      listenable: widget.coordinator,
      builder: (context, _) {
        final byokConfigured = widget.coordinator.byokConfig.isConfigured;
        final proxyUsable = widget.coordinator.hostedProxyConfig.isUsable;
        final quotaStatus = widget.coordinator.hostedQuotaStatus;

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
                      _speechStatus == SpeechStatus.listening
                          ? 'On-Device STT · Listening'
                          : byokConfigured
                          ? 'On-Device STT · Scoped BYOK'
                          : proxyUsable
                          ? 'On-Device STT · Hosted Proxy'
                          : 'On-Device STT & Quick-Parser',
                      style: TooDooTheme.monoNumeric.copyWith(
                        fontSize: 11,
                        color: _speechStatus == SpeechStatus.listening
                            ? TooDooColors.urgencyCoral
                            : TooDooColors.textMuted,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: TextField(
                        key: const Key('assistant_prompt_field'),
                        controller: _promptController,
                        maxLines: 3,
                        minLines: 1,
                        textInputAction: TextInputAction.done,
                        onChanged: _onPromptChanged,
                        onSubmitted: (_) => _parseCurrentInput(),
                        decoration: const InputDecoration(
                          labelText: 'Describe a Reminder or shortcut',
                          hintText: 'e.g. "pay fees in 20m", "stretch every 2h", "what is due?"',
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    IconButton.filledTonal(
                      key: const Key('assistant_mic_button'),
                      tooltip: _speechStatus == SpeechStatus.listening
                          ? 'Stop dictation'
                          : 'Dictate on-device',
                      onPressed: (_saving || _thinking)
                          ? null
                          : _toggleMicrophone,
                      style: IconButton.styleFrom(
                        backgroundColor: _speechStatus == SpeechStatus.listening
                            ? TooDooColors.urgencyCoral.withValues(alpha: 0.22)
                            : TooDooColors.surfaceElevated,
                        foregroundColor: _speechStatus == SpeechStatus.listening
                            ? TooDooColors.urgencyCoral
                            : accent,
                        minimumSize: const Size(48, 48),
                      ),
                      icon: Icon(
                        _speechStatus == SpeechStatus.listening
                            ? Icons.stop_rounded
                            : Icons.mic_none_rounded,
                      ),
                    ),
                  ],
                ),
                if (_speechStatus == SpeechStatus.offlinePackMissing) ...[
                  const SizedBox(height: 10),
                  RetroSurfaceCard(
                    key: const Key('assistant_offline_pack_notice'),
                    borderColor: TooDooColors.amberAccent.withValues(
                      alpha: 0.7,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          _speechMessage ?? 'On-device speech pack not installed. TooDoo refuses cloud STT to keep audio private — download an offline voice pack or type manually.',
                          style: const TextStyle(
                            fontSize: 12,
                            color: TooDooColors.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: OutlinedButton(
                            key: const Key(
                              'assistant_install_speech_pack_button',
                            ),
                            onPressed: () => widget.coordinator.speechBridge
                                .openOfflineSpeechPackSettings(),
                            child: const Text('Install Offline Speech Pack'),
                          ),
                        ),
                      ],
                    ),
                  ),
                ] else if (_speechStatus == SpeechStatus.permissionDenied ||
                    _speechStatus == SpeechStatus.error) ...[
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          _speechMessage ??
                              (_speechStatus == SpeechStatus.permissionDenied
                                  ? 'Microphone access denied. Enable it in App Settings or type manually.'
                                  : 'On-device dictation unavailable. Type manually or try again.'),
                          key: const Key('assistant_speech_status_note'),
                          style: const TextStyle(
                            fontSize: 12,
                            color: TooDooColors.amberAccent,
                          ),
                        ),
                      ),
                      if (_speechStatus == SpeechStatus.permissionDenied) ...[
                        const SizedBox(width: 8),
                        OutlinedButton(
                          key: const Key('assistant_open_app_settings_button'),
                          onPressed: () =>
                              widget.coordinator.speechBridge.openAppSettings(),
                          child: const Text('App Settings'),
                        ),
                      ],
                    ],
                  ),
                ],
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: FilledButton(
                        key: const Key('assistant_parse_button'),
                        onPressed: (_saving || _thinking)
                            ? null
                            : _parseCurrentInput,
                        child: const Text('Preview'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton(
                      key: const Key('assistant_refine_ai_button'),
                      onPressed: (_saving || _thinking)
                          ? null
                          : _handleRefineWithAi,
                      style: OutlinedButton.styleFrom(
                        foregroundColor: TooDooColors.textPrimary,
                        side: const BorderSide(color: TooDooColors.border),
                      ),
                      child: Text(_thinking ? 'Thinking...' : 'Refine with AI'),
                    ),
                  ],
                ),
                if (proxyUsable && !byokConfigured && quotaStatus != null) ...[
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Container(
                      key: const Key('assistant_proxy_quota_badge'),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color:
                            (quotaStatus.isExhausted
                                    ? TooDooColors.urgencyCoral
                                    : accent)
                                .withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color:
                              (quotaStatus.isExhausted
                                      ? TooDooColors.urgencyCoral
                                      : accent)
                                  .withValues(alpha: 0.6),
                        ),
                      ),
                      child: Text(
                        quotaStatus.describeLabel(),
                        style: TooDooTheme.monoNumeric.copyWith(
                          fontSize: 10,
                          fontWeight: FontWeight.w700,
                          color: quotaStatus.isExhausted
                              ? TooDooColors.urgencyCoral
                              : accent,
                        ),
                      ),
                    ),
                  ),
                ],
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
                if (_manualHandoffDraft != null) ...[
                  const SizedBox(height: 10),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: OutlinedButton(
                      key: const Key('assistant_manual_handoff_button'),
                      onPressed: () => Navigator.of(context).pop(
                        AssistantSheetResult.editInSheet(_manualHandoffDraft!),
                      ),
                      child: const Text('Edit in Sheet'),
                    ),
                  ),
                ],
                if (_clarification != null) ...[
                  const SizedBox(height: 12),
                  RetroSurfaceCard(
                    key: const Key('assistant_clarification_card'),
                    borderColor: accent.withValues(alpha: 0.6),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          _clarification!.question,
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: TooDooColors.textPrimary,
                          ),
                        ),
                        if (_clarification!.quickReplyChips.isNotEmpty) ...[
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: [
                              for (
                                var i = 0;
                                i < _clarification!.quickReplyChips.length;
                                i++
                              )
                                ActionChip(
                                  key: Key('assistant_clarification_chip_$i'),
                                  label: Text(
                                    _clarification!.quickReplyChips[i],
                                  ),
                                  backgroundColor: TooDooColors.surfaceElevated,
                                  side: const BorderSide(
                                    color: TooDooColors.border,
                                  ),
                                  labelStyle: const TextStyle(
                                    fontSize: 12,
                                    color: TooDooColors.textPrimary,
                                  ),
                                  onPressed: _thinking
                                      ? null
                                      : () => _selectClarificationChip(
                                          _clarification!.quickReplyChips[i],
                                        ),
                                ),
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
                if (_querySummary != null) ...[
                  const SizedBox(height: 12),
                  RetroSurfaceCard(
                    key: const Key('assistant_query_results_card'),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          _querySummary!.summaryLabel,
                          style: TooDooTheme.monoNumeric.copyWith(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            color: accent,
                          ),
                        ),
                        for (final item in _querySummary!.matches.take(8)) ...[
                          const SizedBox(height: 6),
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  item.title,
                                  style: const TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: TooDooColors.textPrimary,
                                  ),
                                ),
                              ),
                              Text(
                                '${_formatStateLabel(item.state)} · ${formatDateTimeStamp(item.nextTriggerAt)}',
                                style: TooDooTheme.monoNumeric.copyWith(
                                  fontSize: 10,
                                  color: TooDooColors.textMuted,
                                ),
                              ),
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
                if (_pendingAction != null) ...[
                  const SizedBox(height: 12),
                  _ConfirmationCard(
                    action: _pendingAction!,
                    accent: accent,
                    saving: _saving,
                    onSelectAlertMode: (mode) {
                      final draft = _pendingAction?.createDraft;
                      if (draft == null) return;
                      setState(() {
                        _pendingAction = _pendingAction!.withCreateDraft(
                          draft.withAlertMode(
                            mode,
                            widget.coordinator.preferences,
                            preserveSticky: _stickyManuallyToggled,
                          ),
                        );
                      });
                    },
                    onToggleSticky: () {
                      final draft = _pendingAction?.createDraft;
                      if (draft == null) return;
                      setState(() {
                        _stickyManuallyToggled = true;
                        _pendingAction = _pendingAction!.withCreateDraft(
                          draft.copyWith(
                            sticky: !draft.sticky,
                            hasExplicitSticky: true,
                          ),
                        );
                      });
                    },
                    onConfirm: _confirmPendingAction,
                    onEditInSheet: _pendingAction!.canEditSingleInSheet
                        ? () => _openEditInSheetForAction(_pendingAction!)
                        : null,
                    onCancel: () => setState(() {
                      _pendingAction = null;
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
      },
    );
  }
}

class _ConfirmationCard extends StatelessWidget {
  const _ConfirmationCard({
    required this.action,
    required this.accent,
    required this.saving,
    required this.onSelectAlertMode,
    required this.onToggleSticky,
    required this.onConfirm,
    required this.onEditInSheet,
    required this.onCancel,
  });

  final AssistantPendingAction action;
  final Color accent;
  final bool saving;
  final ValueChanged<AlertMode> onSelectAlertMode;
  final VoidCallback onToggleSticky;
  final VoidCallback onConfirm;
  final VoidCallback? onEditInSheet;
  final VoidCallback onCancel;

  String _describeSchedule(AssistantReminderDraft draft) {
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
    final draft = action.createDraft;
    final proposedChanges = action.describeProposedChanges();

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
                draft != null
                    ? (draft.sticky ? 'Sticky' : 'Dismissible')
                    : '${action.targets.length} matched',
                style: TooDooTheme.monoNumeric.copyWith(
                  fontSize: 10,
                  color: TooDooColors.textMuted,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            action.describeHeadline(),
            style: const TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w600,
              color: TooDooColors.textPrimary,
            ),
          ),
          const SizedBox(height: 4),
          if (draft != null) ...[
            Text(
              _describeSchedule(draft),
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
          ] else ...[
            for (final change in proposedChanges)
              Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: Text(
                  change,
                  style: TooDooTheme.monoNumeric.copyWith(
                    fontSize: 11,
                    color: accent,
                  ),
                ),
              ),
            for (final target in action.targets.take(5))
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  '• ${target.title} (${_formatStateLabel(target.state)})',
                  style: TooDooTheme.monoNumeric.copyWith(
                    fontSize: 11,
                    color: TooDooColors.textMuted,
                  ),
                ),
              ),
          ],
          const SizedBox(height: 12),
          Row(
            children: [
              TextButton(
                key: const Key('confirmation_cancel_button'),
                onPressed: saving ? null : onCancel,
                child: const Text('Cancel'),
              ),
              const Spacer(),
              if (onEditInSheet != null) ...[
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
              ],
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
