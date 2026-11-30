import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../data/assistant_http_client.dart';
import '../data/reminder_repository.dart';
import '../domain/app_preferences.dart';
import '../domain/assistant_models.dart';
import '../domain/byok_config.dart';
import '../domain/hosted_proxy_config.dart';
import '../domain/id_generator.dart';
import '../domain/platform_contracts.dart';
import '../domain/speech_contracts.dart';
import '../domain/quiet_hours.dart';
import '../domain/reminder.dart';
import '../domain/schedule_rule.dart';
import '../domain/scoped_assistant.dart';
import 'backup_service.dart';
import 'scoped_assistant_service.dart';

/// Snapshot of resolved [History] records for UI presentation.
class HistorySnapshot {
  const HistorySnapshot({
    required this.archivedOrCompletedReminders,
    required this.completedOccurrences,
    required this.titlesByReminderId,
  });

  final List<Reminder> archivedOrCompletedReminders;
  final List<Occurrence> completedOccurrences;
  final Map<String, String> titlesByReminderId;
}

/// Top-level application coordinator (Seam 1 entry point) managing Reminder
/// lifecycle transitions, SQLite persistence, Follow-Up Nags, Quiet Hours,
/// and native trigger/notification sync.
class ReminderCoordinator extends ChangeNotifier {
  ReminderCoordinator({
    required SqliteReminderRepository repository,
    required Clock clock,
    required PlatformBridge platformBridge,
    SecureStorage? secureStorage,
    SpeechBridge? speechBridge,
    AssistantHttpClient? assistantHttpClient,
    HostedProxyConfig hostedProxyConfig = const HostedProxyConfig(),
    PlayIntegrityAttestationProvider playIntegrityProvider =
        const NoopPlayIntegrityAttestationProvider(),
  }) : this._internal(
         repository,
         clock,
         platformBridge,
         secureStorage ?? MemorySecureStorage(),
         speechBridge ?? const NoopSpeechBridge(),
         assistantHttpClient ?? const DartIoAssistantHttpClient(),
         hostedProxyConfig,
         playIntegrityProvider,
       );

  ReminderCoordinator._internal(
    this._repository,
    this._clock,
    this._platformBridge,
    this._secureStorage,
    this._speechBridge,
    this._assistantHttpClient,
    this._hostedProxyConfig,
    this._playIntegrityProvider,
  );

  final SqliteReminderRepository _repository;
  final Clock _clock;
  final PlatformBridge _platformBridge;
  final SecureStorage _secureStorage;
  final SpeechBridge _speechBridge;
  final AssistantHttpClient _assistantHttpClient;
  HostedProxyConfig _hostedProxyConfig;
  final PlayIntegrityAttestationProvider _playIntegrityProvider;
  final BackupService _backupService = const BackupService();

  SecureStorage get secureStorage => _secureStorage;
  SpeechBridge get speechBridge => _speechBridge;
  AssistantHttpClient get assistantHttpClient => _assistantHttpClient;

  List<Reminder> _timelineReminders = const [];
  QuietHoursConfig _quietHours = const QuietHoursConfig();
  AppPreferences _preferences = const AppPreferences();
  ByokConfig _byokConfig = const ByokConfig();
  ByokCredentials _byokCredentials = const ByokCredentials();
  ProxyQuotaStatus? _hostedQuotaStatus;
  HealthCheckStatus _healthCheckStatus = const HealthCheckStatus.healthy();
  Future<void> _operationChain = Future<void>.value();
  Set<String>? _presentedIdsRecorder;
  String? _queuedTapReminderId;
  String? _suppressedAlertReminderId;

  Future<T> _enqueue<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _operationChain = _operationChain.then((_) async {
      try {
        completer.complete(await action());
      } on Object catch (err, stackTrace) {
        completer.completeError(err, stackTrace);
      }
    });
    return completer.future;
  }

  /// Current local timestamp from [Clock].
  DateTime get currentTime => _clock.now();

  /// Current global [QuietHoursConfig].
  QuietHoursConfig get quietHours => _quietHours;

  /// Current non-secret [AppPreferences].
  AppPreferences get preferences => _preferences;

  /// Current non-secret [ByokConfig] endpoint/model metadata.
  ByokConfig get byokConfig => _byokConfig;

  /// Current BYOK credentials persisted strictly via [SecureStorage].
  ByokCredentials get byokCredentials => _byokCredentials;

  /// Runtime-flagged Hosted Default Proxy configuration (Phase 1 default disabled).
  HostedProxyConfig get hostedProxyConfig => _hostedProxyConfig;

  /// Latest quota status observed from Hosted Proxy responses.
  ProxyQuotaStatus? get hostedQuotaStatus => _hostedQuotaStatus;

  /// Updates the runtime [HostedProxyConfig] flag cleanly, clearing stale quota
  /// telemetry when the proxy is disabled or switched to another endpoint/token.
  void updateHostedProxyConfig(HostedProxyConfig config) {
    if (!config.enabled ||
        config.endpointUrl != _hostedProxyConfig.endpointUrl ||
        config.installToken != _hostedProxyConfig.installToken) {
      _hostedQuotaStatus = null;
    }
    _hostedProxyConfig = config;
    notifyListeners();
  }

  /// Latest OS readiness snapshot from [PlatformBridge].
  HealthCheckStatus get healthCheckStatus => _healthCheckStatus;

  /// Non-null when a notification tap deep-link is queued for the UI.
  String? get queuedTapReminderId => _queuedTapReminderId;

  /// Consumes and clears any queued notification tap target ID.
  String? consumeQueuedTapReminderId() {
    final id = _queuedTapReminderId;
    _queuedTapReminderId = null;
    return id;
  }

  /// Looks up a reminder by [id] from timeline cache or serialized SQLite storage.
  Future<Reminder?> findReminderById(String id) {
    for (final r in _timelineReminders) {
      if (r.id == id) {
        return Future.value(r);
      }
    }
    return _enqueue(() => _repository.findById(id));
  }

  Future<void> _handleTapFromBridge(String reminderId) {
    return _enqueue(() async {
      _suppressedAlertReminderId = reminderId;
      try {
        await _fireDueRemindersLocked(
          notify: false,
          tappedReminderId: reminderId,
        );
      } finally {
        _suppressedAlertReminderId = null;
      }
      await _reloadTimeline();
      _queuedTapReminderId = reminderId;
      notifyListeners();
    });
  }

  @override
  void dispose() {
    _platformBridge.setNotificationTapHandler(null);
    _platformBridge.setHealthCheckChangedHandler(null);
    _platformBridge.setDatabaseChangedHandler(null);
    _speechBridge.dispose();
    super.dispose();
  }

  /// Reminders currently awaiting resolution (`Due`).
  List<Reminder> get dueReminders => _timelineReminders
      .where((r) => r.state == ReminderState.due)
      .toList(growable: false);

  /// Ringing `Alarm`-mode `Due` reminders queued for unified presentation.
  List<Reminder> get ringingAlarmQueue => _timelineReminders
      .where(
        (r) =>
            r.state == ReminderState.due &&
            r.alertMode == AlertMode.alarm &&
            r.alarmRinging,
      )
      .toList(growable: false);

  /// Scheduled or snoozed non-recurring reminders waiting for trigger time.
  List<Reminder> get scheduledReminders => _timelineReminders
      .where(
        (r) =>
            (r.state == ReminderState.scheduled ||
                r.state == ReminderState.snoozed) &&
            r.kind != ReminderKind.recurring,
      )
      .toList(growable: false);

  /// Recurring schedules (`Scheduled`, `Due`, or `Snoozed`).
  List<Reminder> get recurringSchedules => _timelineReminders
      .where((r) => r.kind == ReminderKind.recurring)
      .toList(growable: false);

  /// Loads persisted reminders, Quiet Hours, preferences, and Health Check,
  /// cleans up expired Trash, binds native callbacks, and fires due triggers.
  Future<void> initialize() {
    return _enqueue(() async {
      _platformBridge.setNotificationTapHandler(_handleTapFromBridge);
      _platformBridge.setHealthCheckChangedHandler(() => refreshHealthCheck());
      _platformBridge.setDatabaseChangedHandler(syncFromDatabase);
      _quietHours = await _repository.loadQuietHours();
      _preferences = await _repository.loadPreferences();
      _byokConfig = await _repository.loadByokConfig();
      _byokCredentials = await _loadByokCredentialsFromSecureStorage();
      await _refreshHealthCheckLocked(notify: false);
      await _cleanupExpiredDeletedRemindersLocked();
      await _reloadTimeline();
      final launchId = await _platformBridge.consumeLaunchReminderId();
      if (launchId != null && launchId.isNotEmpty) {
        _suppressedAlertReminderId = launchId;
        try {
          await _fireDueRemindersLocked(
            notify: false,
            tappedReminderId: launchId,
          );
        } finally {
          _suppressedAlertReminderId = null;
        }
        _queuedTapReminderId = launchId;
      } else {
        await _fireDueRemindersLocked(notify: false);
      }
      notifyListeners();
    });
  }

  /// Reloads state after background native shade actions or alarm receivers update SQLite.
  Future<void> syncFromDatabase() {
    return _enqueue(() async {
      final previousTimeline = _timelineReminders;
      _quietHours = await _repository.loadQuietHours();
      _preferences = await _repository.loadPreferences();
      _byokConfig = await _repository.loadByokConfig();
      _byokCredentials = await _loadByokCredentialsFromSecureStorage();
      await _reloadTimeline();
      if (!_timelineStatesEqual(previousTimeline, _timelineReminders)) {
        notifyListeners();
      }
    });
  }

  /// Runs periodic tick maintenance: cleans >=7d Trash, refreshes Health Check,
  /// syncs timeline with SQLite, and triggers due reminders.
  Future<void> runPeriodicMaintenance() {
    return _enqueue(() async {
      final previousTimeline = _timelineReminders;
      await _cleanupExpiredDeletedRemindersLocked();
      final previousHealth = _healthCheckStatus;
      await _refreshHealthCheckLocked(notify: false);
      final healthChanged = _healthCheckStatus != previousHealth;
      final dueChanged = await _fireDueRemindersLocked(notify: false);
      if (!dueChanged) {
        await _reloadTimeline();
      }
      final timelineChanged = !_timelineStatesEqual(
        previousTimeline,
        _timelineReminders,
      );
      if (healthChanged || dueChanged || timelineChanged) {
        notifyListeners();
      }
    });
  }

  static bool _timelineStatesEqual(List<Reminder> a, List<Reminder> b) {
    if (a.length != b.length) {
      return false;
    }
    for (var i = 0; i < a.length; i++) {
      final left = a[i];
      final right = b[i];
      if (left.id != right.id ||
          left.state != right.state ||
          left.updatedAt != right.updatedAt ||
          left.missedCount != right.missedCount ||
          left.nagsSentCount != right.nagsSentCount ||
          left.alarmRinging != right.alarmRinging) {
        return false;
      }
    }
    return true;
  }

  /// Updates global [QuietHoursConfig] and persists it in SQLite.
  Future<void> updateQuietHours(QuietHoursConfig config) {
    return _enqueue(() async {
      await _repository.saveQuietHours(config);
      _quietHours = config;
      notifyListeners();
    });
  }

  /// Validates and persists non-secret [AppPreferences] in SQLite.
  Future<void> updatePreferences(AppPreferences preferences) {
    return _enqueue(() async {
      preferences.validate();
      final previous = _preferences;
      final audioChanged =
          preferences.selectedChime != previous.selectedChime ||
          preferences.vibrationOnly != previous.vibrationOnly;
      final displayChanged =
          audioChanged || preferences.maskLockScreen != previous.maskLockScreen;
      await _repository.savePreferences(preferences);
      _preferences = preferences;
      if (displayChanged) {
        await _rescheduleNextTriggers();
        await _refreshDueNotifications();
      }
      notifyListeners();
    });
  }

  Future<ByokCredentials> _loadByokCredentialsFromSecureStorage() async {
    try {
      final apiKey =
          (await _secureStorage.readSecret(ByokCredentials.secureApiKeyKey)) ??
          '';
      final headersRaw = await _secureStorage.readSecret(
        ByokCredentials.secureCustomHeadersKey,
      );
      var customHeaders = const <String, String>{};
      if (headersRaw != null && headersRaw.trim().isNotEmpty) {
        final decoded = jsonDecode(headersRaw);
        if (decoded is Map) {
          customHeaders = Map.unmodifiable({
            for (final entry in decoded.entries)
              entry.key.toString(): entry.value.toString(),
          });
        }
      }
      return ByokCredentials(apiKey: apiKey, customHeaders: customHeaders);
    } on Object {
      // Never block local Reminder loading if Keystore secrets are unreadable.
      return const ByokCredentials();
    }
  }

  /// Validates endpoint URL rules and persists non-secret BYOK metadata in
  /// SQLite while isolating [credentials] strictly in [SecureStorage].
  Future<void> saveByokSettings({
    required ByokConfig config,
    required ByokCredentials credentials,
  }) {
    return _enqueue(() async {
      final trimmedUrl = config.baseUrl.trim();
      final normalized = config.copyWith(
        baseUrl: trimmedUrl,
        model: config.model.trim(),
      );
      if (trimmedUrl.isNotEmpty) {
        final assessment = EndpointUrlPolicy.evaluate(trimmedUrl);
        if (!assessment.allowed) {
          throw ArgumentError(assessment.reason ?? 'Invalid endpoint URL');
        }
        if (!await _platformBridge.isEndpointUrlAllowed(trimmedUrl)) {
          throw ArgumentError(
            'Native Android URL policy blocked this endpoint.',
          );
        }
      }

      credentials.validate();
      await _repository.saveByokConfig(normalized);

      final trimmedKey = credentials.apiKey.trim();
      if (trimmedKey.isEmpty) {
        await _secureStorage.deleteSecret(ByokCredentials.secureApiKeyKey);
      } else {
        await _secureStorage.writeSecret(
          ByokCredentials.secureApiKeyKey,
          trimmedKey,
        );
      }
      if (credentials.customHeaders.isEmpty) {
        await _secureStorage.deleteSecret(
          ByokCredentials.secureCustomHeadersKey,
        );
      } else {
        await _secureStorage.writeSecret(
          ByokCredentials.secureCustomHeadersKey,
          jsonEncode(credentials.customHeaders),
        );
      }

      _byokConfig = normalized;
      _byokCredentials = ByokCredentials(
        apiKey: trimmedKey,
        customHeaders: Map.unmodifiable(credentials.customHeaders),
      );
      notifyListeners();
    });
  }

  /// Deletes all sensitive BYOK credentials from [SecureStorage].
  Future<void> clearByokCredentials() {
    return _enqueue(() async {
      await _secureStorage.deleteSecret(ByokCredentials.secureApiKeyKey);
      await _secureStorage.deleteSecret(ByokCredentials.secureCustomHeadersKey);
      _byokCredentials = const ByokCredentials();
      notifyListeners();
    });
  }

  /// Runs a minimal 1-token `/chat/completions` probe against BYOK settings.
  Future<ByokProbeResult> testByokConnection({
    ByokConfig? draftConfig,
    ByokCredentials? draftCredentials,
  }) {
    return ByokConnectionProbe.run(
      config: draftConfig ?? _byokConfig,
      credentials: draftCredentials ?? _byokCredentials,
      platformBridge: _platformBridge,
      httpClient: _assistantHttpClient,
    );
  }

  /// Queries OS readiness status via [PlatformBridge].
  Future<HealthCheckStatus> refreshHealthCheck({bool notify = true}) {
    return _enqueue(() => _refreshHealthCheckLocked(notify: notify));
  }

  Future<HealthCheckStatus> _refreshHealthCheckLocked({
    required bool notify,
  }) async {
    final previous = _healthCheckStatus;
    final next = await _platformBridge.getHealthCheckStatus();
    if (next != previous) {
      _healthCheckStatus = next;
      if (!previous.exactAlarmsAllowed && next.exactAlarmsAllowed) {
        await _rescheduleNextTriggers();
      }
      if (!previous.notificationsGranted && next.notificationsGranted) {
        await _refreshDueNotifications();
      }
      if (notify) {
        notifyListeners();
      }
    }
    return _healthCheckStatus;
  }

  /// Opens the relevant OS settings pane for [issue].
  Future<void> openHealthCheckSetting(HealthCheckIssue issue) {
    return _platformBridge.openHealthCheckSetting(issue);
  }

  /// Serializes all SQLite scheduling records and non-secret settings to JSON.
  Future<String> exportBackupJson() {
    return _enqueue(() async {
      final reminders = await _repository.listAllReminders();
      final occurrences = await _repository.listAllOccurrences();
      return _backupService.encodeBackup(
        reminders: reminders,
        occurrences: occurrences,
        quietHours: _quietHours,
        preferences: _preferences,
        exportedAt: _clock.now(),
        byokConfig: _byokConfig,
      );
    });
  }

  /// Validates a versioned JSON backup before atomically restoring SQLite,
  /// re-presenting `Due` alerts, and recalculating future triggers via [PlatformBridge].
  Future<void> importBackupJson(String rawJson) {
    return _enqueue(() async {
      final snapshot = _backupService.decodeAndValidate(rawJson);
      final previousIds = (await _repository.listAllReminders())
          .map((r) => r.id)
          .toList();

      await _repository.restoreSnapshot(
        reminders: snapshot.reminders,
        occurrences: snapshot.occurrences,
        quietHours: snapshot.quietHours,
        preferences: snapshot.preferences,
        byokConfig: snapshot.byokConfig,
      );
      _quietHours = snapshot.quietHours;
      _preferences = snapshot.preferences;
      _byokConfig = snapshot.byokConfig ?? const ByokConfig();

      for (final id in previousIds) {
        await _platformBridge.cancelTrigger(id);
        await _clearNotificationsAndAudio(id);
      }

      await _cleanupExpiredDeletedRemindersLocked();
      await _reloadTimeline();

      final alertedDuringFire = <String>{};
      _presentedIdsRecorder = alertedDuringFire;
      try {
        await _fireDueRemindersLocked(notify: false);
      } finally {
        _presentedIdsRecorder = null;
      }
      await _reloadTimeline();

      final now = _clock.now();
      for (final reminder in _timelineReminders) {
        if (reminder.state == ReminderState.due &&
            !alertedDuringFire.contains(reminder.id) &&
            (reminder.sticky || reminder.alarmRinging)) {
          await _presentDueAlert(
            reminder,
            silent:
                !reminder.alarmRinging ||
                _isSilentDelivery(reminder.alertMode, now),
          );
        }
      }

      await _rescheduleNextTriggers();
      notifyListeners();
    });
  }

  Future<void> _rescheduleNextTriggers() async {
    for (final reminder in _timelineReminders) {
      final hasNextTrigger =
          reminder.state == ReminderState.scheduled ||
          reminder.state == ReminderState.snoozed ||
          (reminder.state == ReminderState.due &&
              (reminder.nextOccurrenceAt != null ||
                  reminder.nextNagAt != null));
      if (hasNextTrigger) {
        await _schedulePlatformTrigger(reminder);
      }
    }
  }

  Future<void> _refreshDueNotifications() async {
    for (final reminder in _timelineReminders) {
      if (reminder.state == ReminderState.due &&
          (reminder.sticky || reminder.alertMode == AlertMode.normal)) {
        await _presentDueAlert(reminder, silent: true);
      }
    }
  }

  ({AlertMode alertMode, bool sticky, FollowUpNagConfig? nag})
  _resolveCreationDefaults({
    AlertMode? alertMode,
    bool? sticky,
    FollowUpNagConfig? followUpNag,
  }) {
    final resolvedMode = alertMode ?? _preferences.defaultAlertMode;
    final resolvedSticky =
        sticky ?? _preferences.defaultStickyFor(resolvedMode);
    final resolvedNag = followUpNag?.withDefaultMaxCount(
      _preferences.defaultFollowUpNagMaxCount,
    );
    resolvedNag?.validate();
    return (alertMode: resolvedMode, sticky: resolvedSticky, nag: resolvedNag);
  }

  /// Persists and schedules a validated [AssistantReminderDraft] only after
  /// explicit user Confirmation Card approval.
  Future<Reminder> confirmAssistantDraft(AssistantReminderDraft draft) {
    final cleanTitle = draft.title.trim();
    if (cleanTitle.isEmpty) {
      return Future.error(ArgumentError('Reminder title cannot be empty'));
    }
    switch (draft.kind) {
      case ReminderKind.countdown:
        final offset = draft.countdownOffset ?? const Duration(minutes: 15);
        return createCountdownReminder(
          CountdownReminderInput(
            title: cleanTitle,
            offset: offset,
            alertMode: draft.alertMode,
            sticky: draft.sticky,
            followUpNag: draft.followUpNag,
          ),
        );
      case ReminderKind.recurring:
        final rule = draft.scheduleRule;
        if (rule == null) {
          return Future.error(
            ArgumentError('Recurring Schedule draft requires a ScheduleRule'),
          );
        }
        final now = _clock.now();
        final candidate = draft.triggerAt;
        final firstTrigger = (candidate != null && !candidate.isBefore(now))
            ? candidate
            : (ScheduleCalculator.computeNextTrigger(
                    anchorTime: now,
                    rule: rule,
                    totalIssuedCount: 0,
                  ) ??
                  now);
        return createRecurringSchedule(
          RecurringScheduleInput(
            title: cleanTitle,
            firstTriggerAt: firstTrigger,
            rule: rule,
            alertMode: draft.alertMode,
            sticky: draft.sticky,
            followUpNag: draft.followUpNag,
            timezoneAnchor: draft.timezoneAnchor,
          ),
        );
      case ReminderKind.oneShotDatetime:
        final triggerAt = draft.triggerAt;
        if (triggerAt == null) {
          return Future.error(
            ArgumentError('One-shot Reminder draft requires a scheduled time'),
          );
        }
        return createOneShotReminder(
          OneShotReminderInput(
            title: cleanTitle,
            triggerAt: triggerAt,
            alertMode: draft.alertMode,
            sticky: draft.sticky,
            followUpNag: draft.followUpNag,
            timezoneAnchor: draft.timezoneAnchor,
          ),
        );
    }
  }

  /// Sends a scoped, aggregate-count-only prompt turn to the configured BYOK AI
  /// client and resolves any filters locally against SQLite.
  Future<AssistantTurnOutcome> submitAiAssistantPrompt({
    required String prompt,
    required List<AssistantHistoryMessage> history,
    required int clarificationTurnsUsed,
  }) async {
    final snapshot = await _enqueue(() async {
      final allReminders = await _repository.listAllReminders();
      return (
        allReminders: allReminders,
        byokConfig: _byokConfig,
        byokCredentials: _byokCredentials,
        hostedProxyConfig: _hostedProxyConfig,
        hostedQuotaStatus: _hostedQuotaStatus,
        preferences: _preferences,
      );
    });
    final outcome = await ScopedAssistantService.runTurn(
      prompt: prompt,
      history: history,
      clarificationTurnsUsed: clarificationTurnsUsed,
      byokConfig: snapshot.byokConfig,
      byokCredentials: snapshot.byokCredentials,
      hostedProxyConfig: snapshot.hostedProxyConfig,
      currentHostedQuota: snapshot.hostedQuotaStatus,
      playIntegrityProvider: _playIntegrityProvider,
      allReminders: snapshot.allReminders,
      preferences: snapshot.preferences,
      clock: _clock,
      platformBridge: _platformBridge,
      httpClient: _assistantHttpClient,
    );
    if (outcome.quotaStatus != null &&
        _hostedProxyConfig.enabled &&
        _hostedProxyConfig.endpointUrl ==
            snapshot.hostedProxyConfig.endpointUrl &&
        _hostedProxyConfig.installToken ==
            snapshot.hostedProxyConfig.installToken) {
      _hostedQuotaStatus = outcome.quotaStatus;
      notifyListeners();
    }
    return outcome;
  }

  /// Executes a user-confirmed [AssistantPendingAction] atomically inside one
  /// serialized queue turn and single SQLite transaction before syncing OS triggers.
  Future<List<Reminder>> executeConfirmedAssistantAction(
    AssistantPendingAction action,
  ) {
    if (action.isCreate) {
      final draft = action.createDraft;
      if (draft == null) {
        return Future.error(ArgumentError('Create action requires a draft'));
      }
      return confirmAssistantDraft(draft).then((saved) => [saved]);
    }
    if (action.targets.isEmpty) {
      return Future.error(ArgumentError('Assistant action has no targets'));
    }

    return _enqueue(() async {
      final now = _clock.now();
      final nextReminders = <Reminder>[];
      final newOccurrences = <Occurrence>[];
      final nextTriggerTargets = <Reminder>[];
      final duePresentationTargets = <Reminder>[];

      // Pre-load and validate every target before writing SQLite or OS triggers.
      for (final target in action.targets) {
        final existing = await _requireReminder(target.id);
        _requireMutableActiveState(existing, action.type.wireKey);

        switch (action.type) {
          case AssistantIntentType.snoozeReminder:
            final snoozeDuration =
                action.snoozeDuration ?? const Duration(minutes: 15);
            if (snoozeDuration <= Duration.zero) {
              throw ArgumentError('Snooze duration must be positive');
            }
            final snoozed = existing.copyWith(
              state: ReminderState.snoozed,
              snoozedUntil: now.add(snoozeDuration),
              nagsSentCount: 0,
              clearNextNagAt: true,
              alarmRinging: false,
              updatedAt: now,
            );
            nextReminders.add(snoozed);
            nextTriggerTargets.add(snoozed);
          case AssistantIntentType.completeReminder:
            final planned = await _planCompletionInBatch(existing, now);
            nextReminders.add(planned.reminder);
            if (planned.occurrence != null) {
              newOccurrences.add(planned.occurrence!);
            }
            if (planned.reminder.state == ReminderState.scheduled) {
              nextTriggerTargets.add(planned.reminder);
            }
          case AssistantIntentType.archiveReminder:
            final archived =
                _resetRuntimeAlerts(
                  existing,
                  ReminderState.archived,
                  now,
                ).copyWith(
                  clearSnoozedUntil: true,
                  clearNextOccurrenceAt: true,
                  missedCount: 0,
                );
            nextReminders.add(archived);
          case AssistantIntentType.deleteReminder:
            final deleted = _resetRuntimeAlerts(
              existing,
              ReminderState.deleted,
              now,
            ).copyWith(deletedAt: now, preDeleteState: existing.state);
            nextReminders.add(deleted);
          case AssistantIntentType.updateReminder:
            final updated = _planAssistantUpdate(existing, action, now);
            nextReminders.add(updated);
            if (updated.state == ReminderState.scheduled ||
                updated.state == ReminderState.snoozed) {
              nextTriggerTargets.add(updated);
            } else if (updated.state == ReminderState.due) {
              duePresentationTargets.add(updated);
              if (updated.nextNagAt != null ||
                  updated.nextOccurrenceAt != null) {
                nextTriggerTargets.add(updated);
              }
            }
          case AssistantIntentType.createReminder:
          case AssistantIntentType.queryReminders:
          case AssistantIntentType.askClarification:
            break;
        }
      }

      await _repository.saveAssistantBatch(
        reminders: nextReminders,
        occurrences: newOccurrences,
      );

      for (final updated in nextReminders) {
        await _clearNotificationsAndAudio(updated.id);
        await _platformBridge.cancelTrigger(updated.id);
      }
      for (final toPresent in duePresentationTargets) {
        await _presentDueAlert(
          toPresent,
          silent: _isSilentDelivery(toPresent.alertMode, now),
        );
      }
      for (final toSchedule in nextTriggerTargets) {
        await _schedulePlatformTrigger(toSchedule);
      }

      await _reloadTimeline();
      notifyListeners();
      return nextReminders;
    });
  }

  void _requireMutableActiveState(Reminder existing, String operation) {
    if (existing.state != ReminderState.scheduled &&
        existing.state != ReminderState.due &&
        existing.state != ReminderState.snoozed) {
      throw StateError(
        'Cannot $operation a ${existing.state.storageKey} Reminder',
      );
    }
  }

  Future<({Reminder reminder, Occurrence? occurrence})> _planCompletionInBatch(
    Reminder existing,
    DateTime now,
  ) async {
    if (existing.kind == ReminderKind.recurring &&
        existing.scheduleRule != null) {
      final rule = existing.scheduleRule!;
      final open = await _repository.findOpenOccurrence(existing.id);
      var updatedRule = rule;
      late final Occurrence loggedOccurrence;
      if (open != null) {
        loggedOccurrence = open.copyWith(
          resolvedAt: now,
          resolution: OccurrenceResolution.completed,
        );
      } else {
        updatedRule = rule.copyWith(
          issuedOccurrences: rule.issuedOccurrences + 1,
        );
        loggedOccurrence = Occurrence(
          id: generateUuidV4(),
          reminderId: existing.id,
          scheduledFor: existing.scheduledAt,
          firedAt: now,
          resolvedAt: now,
          resolution: OccurrenceResolution.completed,
          missedCount: 1,
        );
      }

      DateTime? nextTrigger;
      if (updatedRule.anchorMode == AnchorMode.afterCompletion) {
        nextTrigger = ScheduleCalculator.computeNextTrigger(
          anchorTime: now,
          rule: updatedRule,
          totalIssuedCount: updatedRule.issuedOccurrences,
        );
      } else if (existing.state == ReminderState.scheduled) {
        nextTrigger = ScheduleCalculator.computeNextTrigger(
          anchorTime: existing.scheduledAt,
          rule: updatedRule,
          totalIssuedCount: updatedRule.issuedOccurrences,
        );
      } else {
        nextTrigger = existing.nextOccurrenceAt;
      }

      if (nextTrigger == null) {
        final completed =
            _resetRuntimeAlerts(
              existing.copyWith(scheduleRule: updatedRule),
              ReminderState.completed,
              now,
            ).copyWith(
              clearSnoozedUntil: true,
              clearNextOccurrenceAt: true,
              missedCount: 0,
            );
        return (reminder: completed, occurrence: loggedOccurrence);
      }

      final rescheduled = existing.copyWith(
        state: ReminderState.scheduled,
        clearSnoozedUntil: true,
        clearNextOccurrenceAt: true,
        missedCount: 0,
        nagsSentCount: 0,
        clearNextNagAt: true,
        alarmRinging: false,
        scheduledAt: nextTrigger,
        scheduleRule: updatedRule,
        updatedAt: now,
      );
      return (reminder: rescheduled, occurrence: loggedOccurrence);
    }

    final completed =
        _resetRuntimeAlerts(existing, ReminderState.completed, now).copyWith(
          clearSnoozedUntil: true,
          clearNextOccurrenceAt: true,
          missedCount: 0,
        );
    return (reminder: completed, occurrence: null);
  }

  Reminder _planAssistantUpdate(
    Reminder existing,
    AssistantPendingAction action,
    DateTime now,
  ) {
    final nextTitle = action.newTitle != null
        ? _validateTitle(action.newTitle!)
        : existing.title;
    final nextAlertMode = action.newAlertMode ?? existing.alertMode;
    final nextSticky = action.newSticky ?? existing.sticky;

    // Metadata-only update: preserve kind, state, scheduledAt, snoozedUntil,
    // nextOccurrenceAt, and scheduleRule intact across Scheduled/Due/Snoozed/Countdown/Recurring.
    if (action.newTriggerAt == null && action.newCountdownOffset == null) {
      final downgradeAlarm =
          existing.state == ReminderState.due &&
          _isAlarmDowngraded(nextAlertMode, now);
      return existing.copyWith(
        title: nextTitle,
        alertMode: nextAlertMode,
        sticky: nextSticky,
        alarmRinging:
            existing.state == ReminderState.due &&
            nextAlertMode == AlertMode.alarm &&
            !downgradeAlarm,
        updatedAt: now,
      );
    }

    if (existing.kind == ReminderKind.recurring &&
        existing.scheduleRule != null &&
        action.newCountdownOffset == null) {
      final targetTime = action.newTriggerAt ?? existing.scheduledAt;
      final aligned = ScheduleCalculator.alignInitialTrigger(
        targetTime,
        existing.scheduleRule!,
      );
      if (aligned == null ||
          (aligned.isBefore(now) && existing.state != ReminderState.due)) {
        throw ArgumentError('First trigger must fall within rule bounds');
      }
      final nextState = aligned.isAfter(now)
          ? ReminderState.scheduled
          : ReminderState.due;
      final nextNag = nextState == ReminderState.due
          ? _computeNagAfterEdit(existing, existing.followUpNag, now)
          : null;
      final downgradeAlarm =
          nextState == ReminderState.due &&
          _isAlarmDowngraded(nextAlertMode, now);
      final preservedNextOcc = nextState == ReminderState.due
          ? existing.nextOccurrenceAt
          : null;
      return existing.copyWith(
        title: nextTitle,
        alertMode: nextAlertMode,
        sticky: nextSticky,
        scheduledAt: aligned,
        nextOccurrenceAt: preservedNextOcc,
        clearNextOccurrenceAt: preservedNextOcc == null,
        state: nextState,
        clearSnoozedUntil: true,
        nagsSentCount: nextState == ReminderState.scheduled
            ? 0
            : existing.nagsSentCount,
        nextNagAt: nextNag,
        clearNextNagAt: nextNag == null,
        alarmRinging:
            nextState == ReminderState.due &&
            nextAlertMode == AlertMode.alarm &&
            !downgradeAlarm,
        updatedAt: now,
      );
    }

    if (action.newCountdownOffset != null) {
      final offset = action.newCountdownOffset!;
      if (offset <= Duration.zero) {
        throw ArgumentError('Countdown offset must be greater than zero');
      }
      final targetAt = now.add(offset);
      return existing.copyWith(
        title: nextTitle,
        kind: ReminderKind.countdown,
        alertMode: nextAlertMode,
        sticky: nextSticky,
        scheduledAt: targetAt,
        clearNextOccurrenceAt: true,
        state: ReminderState.scheduled,
        clearSnoozedUntil: true,
        clearScheduleRule: true,
        nagsSentCount: 0,
        clearNextNagAt: true,
        alarmRinging: false,
        updatedAt: now,
      );
    }

    final triggerAt = action.newTriggerAt!;
    final isFuture = triggerAt.isAfter(now);
    if (!isFuture && existing.state != ReminderState.due) {
      throw ArgumentError('Reminder trigger time must be in the future');
    }
    final nextState = isFuture ? ReminderState.scheduled : ReminderState.due;
    final nextNag = nextState == ReminderState.due
        ? _computeNagAfterEdit(existing, existing.followUpNag, now)
        : null;
    final downgradeAlarm =
        nextState == ReminderState.due &&
        _isAlarmDowngraded(nextAlertMode, now);
    return existing.copyWith(
      title: nextTitle,
      kind: existing.kind == ReminderKind.countdown
          ? ReminderKind.countdown
          : ReminderKind.oneShotDatetime,
      alertMode: nextAlertMode,
      sticky: nextSticky,
      scheduledAt: triggerAt,
      clearNextOccurrenceAt: true,
      state: nextState,
      clearSnoozedUntil: true,
      clearScheduleRule: true,
      nagsSentCount: isFuture ? 0 : existing.nagsSentCount,
      nextNagAt: nextNag,
      clearNextNagAt: nextNag == null,
      alarmRinging:
          nextState == ReminderState.due &&
          nextAlertMode == AlertMode.alarm &&
          !downgradeAlarm,
      updatedAt: now,
    );
  }

  /// Creates and schedules a one-shot exact-datetime [Reminder].
  Future<Reminder> createOneShotReminder(OneShotReminderInput input) {
    return _enqueue(() async {
      final trimmedTitle = _validateTitle(input.title);
      final defaults = _resolveCreationDefaults(
        alertMode: input.alertMode,
        sticky: input.sticky,
        followUpNag: input.followUpNag,
      );
      final now = _clock.now();
      if (!input.triggerAt.isAfter(now)) {
        throw ArgumentError('Reminder trigger time must be in the future');
      }

      final reminder = Reminder(
        id: generateUuidV4(),
        title: trimmedTitle,
        notes: _normalizeOptionalText(input.notes),
        kind: ReminderKind.oneShotDatetime,
        state: ReminderState.scheduled,
        alertMode: defaults.alertMode,
        sticky: defaults.sticky,
        scheduledAt: input.triggerAt,
        timezoneAnchor: input.timezoneAnchor,
        utcOffsetMinutes: _clock.utcOffset.inMinutes,
        followUpNag: defaults.nag,
        createdAt: now,
        updatedAt: now,
      );

      return _persistAndScheduleNew(reminder);
    });
  }

  /// Creates and schedules a relative-offset [Countdown] [Reminder].
  Future<Reminder> createCountdownReminder(CountdownReminderInput input) {
    return _enqueue(() async {
      final trimmedTitle = _validateTitle(input.title);
      final defaults = _resolveCreationDefaults(
        alertMode: input.alertMode,
        sticky: input.sticky,
        followUpNag: input.followUpNag,
      );
      if (input.offset <= Duration.zero) {
        throw ArgumentError('Countdown offset must be positive');
      }
      final now = _clock.now();

      final reminder = Reminder(
        id: generateUuidV4(),
        title: trimmedTitle,
        notes: _normalizeOptionalText(input.notes),
        kind: ReminderKind.countdown,
        state: ReminderState.scheduled,
        alertMode: defaults.alertMode,
        sticky: defaults.sticky,
        scheduledAt: now.add(input.offset),
        timezoneAnchor: TimezoneAnchor.utcInstant,
        utcOffsetMinutes: _clock.utcOffset.inMinutes,
        followUpNag: defaults.nag,
        createdAt: now,
        updatedAt: now,
      );

      return _persistAndScheduleNew(reminder);
    });
  }

  /// Creates and schedules a [Recurring Schedule] [Reminder].
  Future<Reminder> createRecurringSchedule(RecurringScheduleInput input) {
    return _enqueue(() async {
      final trimmedTitle = _validateTitle(input.title);
      final defaults = _resolveCreationDefaults(
        alertMode: input.alertMode,
        sticky: input.sticky,
        followUpNag: input.followUpNag,
      );
      ScheduleCalculator.validateRule(input.rule);
      final now = _clock.now();
      final aligned = ScheduleCalculator.alignInitialTrigger(
        input.firstTriggerAt,
        input.rule,
      );
      if (aligned == null || aligned.isBefore(now)) {
        throw ArgumentError('First trigger must fall within rule bounds');
      }

      final reminder = Reminder(
        id: generateUuidV4(),
        title: trimmedTitle,
        notes: _normalizeOptionalText(input.notes),
        kind: ReminderKind.recurring,
        state: ReminderState.scheduled,
        alertMode: defaults.alertMode,
        sticky: defaults.sticky,
        scheduledAt: aligned,
        timezoneAnchor: input.timezoneAnchor,
        utcOffsetMinutes: _clock.utcOffset.inMinutes,
        followUpNag: defaults.nag,
        scheduleRule: input.rule,
        createdAt: now,
        updatedAt: now,
      );

      return _persistAndScheduleNew(reminder);
    });
  }

  /// Updates an existing one-shot [Reminder] and re-syncs OS triggers/alerts.
  Future<Reminder> updateOneShotReminder({
    required String id,
    required OneShotReminderInput input,
  }) {
    return _enqueue(() async {
      final existing = await _requireReminder(id);
      final trimmedTitle = _validateTitle(input.title);
      input.followUpNag?.validate();
      final normalizedNotes = _normalizeOptionalText(input.notes);
      final now = _clock.now();

      final isFuture = input.triggerAt.isAfter(now);
      if (!isFuture && existing.state != ReminderState.due) {
        throw ArgumentError('Reminder trigger time must be in the future');
      }

      final alertMode = input.alertMode ?? existing.alertMode;
      final sticky = input.sticky ?? existing.sticky;
      final nextState = isFuture ? ReminderState.scheduled : ReminderState.due;
      final nextNag = nextState == ReminderState.due
          ? _computeNagAfterEdit(existing, input.followUpNag, now)
          : null;
      final downgradeAlarm =
          nextState == ReminderState.due && _isAlarmDowngraded(alertMode, now);

      final updated = existing.copyWith(
        title: trimmedTitle,
        notes: normalizedNotes,
        clearNotes: normalizedNotes == null,
        kind: ReminderKind.oneShotDatetime,
        alertMode: alertMode,
        sticky: sticky,
        scheduledAt: input.triggerAt,
        clearNextOccurrenceAt: true,
        state: nextState,
        clearSnoozedUntil: true,
        timezoneAnchor: input.timezoneAnchor,
        utcOffsetMinutes: _clock.utcOffset.inMinutes,
        followUpNag: input.followUpNag,
        clearFollowUpNag: input.followUpNag == null,
        nagsSentCount: isFuture ? 0 : existing.nagsSentCount,
        nextNagAt: nextNag,
        clearNextNagAt: nextNag == null,
        alarmRinging:
            nextState == ReminderState.due &&
            alertMode == AlertMode.alarm &&
            !downgradeAlarm,
        clearScheduleRule: true,
        updatedAt: now,
      );

      return _saveUpdatedReminder(updated, now);
    });
  }

  /// Updates an existing [Countdown] [Reminder] and re-syncs its OS trigger.
  Future<Reminder> updateCountdownReminder({
    required String id,
    required CountdownReminderInput input,
  }) {
    return _enqueue(() async {
      final existing = await _requireReminder(id);
      final trimmedTitle = _validateTitle(input.title);
      input.followUpNag?.validate();
      if (input.offset <= Duration.zero) {
        throw ArgumentError('Countdown offset must be positive');
      }
      final normalizedNotes = _normalizeOptionalText(input.notes);
      final now = _clock.now();
      final alertMode = input.alertMode ?? existing.alertMode;
      final sticky = input.sticky ?? existing.sticky;

      final updated = existing.copyWith(
        title: trimmedTitle,
        notes: normalizedNotes,
        clearNotes: normalizedNotes == null,
        kind: ReminderKind.countdown,
        state: ReminderState.scheduled,
        alertMode: alertMode,
        sticky: sticky,
        scheduledAt: now.add(input.offset),
        clearNextOccurrenceAt: true,
        clearSnoozedUntil: true,
        timezoneAnchor: TimezoneAnchor.utcInstant,
        utcOffsetMinutes: _clock.utcOffset.inMinutes,
        followUpNag: input.followUpNag,
        clearFollowUpNag: input.followUpNag == null,
        nagsSentCount: 0,
        clearNextNagAt: true,
        alarmRinging: false,
        clearScheduleRule: true,
        updatedAt: now,
      );

      return _saveUpdatedReminder(updated, now);
    });
  }

  /// Updates an existing [Reminder] as a [Recurring Schedule].
  Future<Reminder> updateRecurringSchedule({
    required String id,
    required RecurringScheduleInput input,
  }) {
    return _enqueue(() async {
      final existing = await _requireReminder(id);
      final trimmedTitle = _validateTitle(input.title);
      input.followUpNag?.validate();
      ScheduleCalculator.validateRule(input.rule);
      final normalizedNotes = _normalizeOptionalText(input.notes);
      final now = _clock.now();

      final aligned = ScheduleCalculator.alignInitialTrigger(
        input.firstTriggerAt,
        input.rule,
      );
      if (aligned == null ||
          (aligned.isBefore(now) && existing.state != ReminderState.due)) {
        throw ArgumentError('First trigger must fall within rule bounds');
      }

      final alertMode = input.alertMode ?? existing.alertMode;
      final sticky = input.sticky ?? existing.sticky;
      final nextState = aligned.isAfter(now)
          ? ReminderState.scheduled
          : ReminderState.due;
      final nextNag = nextState == ReminderState.due
          ? _computeNagAfterEdit(existing, input.followUpNag, now)
          : null;
      final downgradeAlarm =
          nextState == ReminderState.due && _isAlarmDowngraded(alertMode, now);

      final updated = existing.copyWith(
        title: trimmedTitle,
        notes: normalizedNotes,
        clearNotes: normalizedNotes == null,
        kind: ReminderKind.recurring,
        alertMode: alertMode,
        sticky: sticky,
        scheduledAt: aligned,
        clearNextOccurrenceAt: true,
        state: nextState,
        clearSnoozedUntil: true,
        timezoneAnchor: input.timezoneAnchor,
        utcOffsetMinutes: _clock.utcOffset.inMinutes,
        followUpNag: input.followUpNag,
        clearFollowUpNag: input.followUpNag == null,
        nagsSentCount: nextState == ReminderState.scheduled
            ? 0
            : existing.nagsSentCount,
        nextNagAt: nextNag,
        clearNextNagAt: nextNag == null,
        alarmRinging:
            nextState == ReminderState.due &&
            alertMode == AlertMode.alarm &&
            !downgradeAlarm,
        scheduleRule: input.rule.copyWith(
          issuedOccurrences: existing.scheduleRule?.issuedOccurrences ?? 0,
        ),
        updatedAt: now,
      );

      return _saveUpdatedReminder(updated, now);
    });
  }

  /// Evaluates scheduled, snoozed, coalescing, and Follow-Up Nag triggers.
  Future<void> fireDueReminders() {
    return _enqueue(() => _fireDueRemindersLocked(notify: true));
  }

  Future<bool> _fireDueRemindersLocked({
    required bool notify,
    String? tappedReminderId,
  }) async {
    final now = _clock.now();
    final candidates = await _repository.listByStates([
      ReminderState.scheduled,
      ReminderState.snoozed,
      ReminderState.due,
    ]);
    var changed = false;

    for (final reminder in candidates) {
      if (reminder.state == ReminderState.due) {
        final coalesced = await _coalesceDueOrSnoozedRecurring(reminder, now);
        final current = coalesced
            ? (await _repository.findById(reminder.id))!
            : reminder;
        final nagged = await _evaluateFollowUpNag(current, now);
        if (coalesced || nagged) {
          changed = true;
        }
        continue;
      }

      if (reminder.state == ReminderState.snoozed) {
        final snoozeElapsed =
            reminder.snoozedUntil != null &&
            !reminder.snoozedUntil!.isAfter(now);
        final coalesced = await _coalesceDueOrSnoozedRecurring(
          reminder,
          now,
          suppressNotification: !snoozeElapsed,
        );
        if (snoozeElapsed) {
          final current = coalesced
              ? (await _repository.findById(reminder.id))!
              : reminder;
          await _triggerScheduledOrSnoozed(current, now);
          changed = true;
        } else if (coalesced) {
          changed = true;
        }
        continue;
      }

      final isTapWithinDrift =
          reminder.id == tappedReminderId &&
          !reminder.scheduledAt.isAfter(now.add(const Duration(seconds: 5)));
      if (reminder.scheduledAt.isAfter(now) && !isTapWithinDrift) {
        continue;
      }

      await _triggerScheduledOrSnoozed(reminder, now);
      changed = true;
    }

    if (changed) {
      await _reloadTimeline();
      if (notify) {
        notifyListeners();
      }
    }
    return changed;
  }

  /// Defers a [Reminder] by [duration], clearing active Sticky/Alarm alerts
  /// and resetting any pending Follow-Up Nag sequence until re-firing.
  Future<Reminder> snoozeReminder(String id, Duration duration) {
    return _enqueue(() => _snoozeReminderLocked(id, duration));
  }

  Future<Reminder> _snoozeReminderLocked(String id, Duration duration) async {
    if (duration <= Duration.zero) {
      throw ArgumentError('Snooze duration must be positive');
    }
    final existing = await _requireReminder(id);
    _requireMutableActiveState(existing, 'snooze');
    final now = _clock.now();
    final snoozed = existing.copyWith(
      state: ReminderState.snoozed,
      snoozedUntil: now.add(duration),
      nagsSentCount: 0,
      clearNextNagAt: true,
      alarmRinging: false,
      updatedAt: now,
    );

    await _repository.save(snoozed);
    await _clearNotificationsAndAudio(id);
    await _schedulePlatformTrigger(snoozed);
    await _reloadTimeline();
    notifyListeners();
    return snoozed;
  }

  /// Marks all currently ringing queued Alarms as Completed.
  Future<void> completeAllRingingAlarms() {
    return _enqueue(() async {
      final ids = ringingAlarmQueue.map((r) => r.id).toList();
      for (final id in ids) {
        await _completeReminderLocked(id);
      }
    });
  }

  /// Snoozes all currently ringing queued Alarms by [duration].
  Future<void> snoozeAllRingingAlarms(Duration duration) {
    return _enqueue(() async {
      final ids = ringingAlarmQueue.map((r) => r.id).toList();
      for (final id in ids) {
        await _snoozeReminderLocked(id, duration);
      }
    });
  }

  /// Marks a [Reminder] or current recurring [Occurrence] as Completed.
  Future<Reminder> completeReminder(String id) {
    return _enqueue(() => _completeReminderLocked(id));
  }

  Future<Reminder> _completeReminderLocked(String id) async {
    final existing = await _requireReminder(id);
    _requireMutableActiveState(existing, 'complete');
    final now = _clock.now();

    if (existing.kind == ReminderKind.recurring &&
        existing.scheduleRule != null) {
      return _completeRecurringOccurrence(existing, now);
    }

    final completed = await _persistCompleted(existing, now);
    await _clearNotificationsAndAudio(id);
    await _reloadTimeline();
    notifyListeners();
    return completed;
  }

  /// Manually retires a Scheduled, Due, or Snoozed [Reminder] without marking it
  /// Completed, halting triggers and alerts while preserving History.
  Future<Reminder> archiveReminder(String id) {
    return _enqueue(() async {
      final existing = await _requireReminder(id);
      if (existing.state != ReminderState.scheduled &&
          existing.state != ReminderState.due &&
          existing.state != ReminderState.snoozed) {
        throw StateError(
          'Only Scheduled, Due, or Snoozed reminders can be Archived',
        );
      }
      final now = _clock.now();
      final archived =
          _resetRuntimeAlerts(existing, ReminderState.archived, now).copyWith(
            clearSnoozedUntil: true,
            clearNextOccurrenceAt: true,
            missedCount: 0,
          );

      await _repository.save(archived);
      await _cancelAlertsAndReload(id);
      return archived;
    });
  }

  /// Moves a [Reminder] to Deleted (7-day Trash), canceling active alerts.
  Future<Reminder> deleteReminder(String id) {
    return _enqueue(() async {
      final existing = await _requireReminder(id);
      final now = _clock.now();
      final priorState = existing.state == ReminderState.deleted
          ? (existing.preDeleteState ?? ReminderState.scheduled)
          : existing.state;
      final deleted = _resetRuntimeAlerts(
        existing,
        ReminderState.deleted,
        now,
      ).copyWith(deletedAt: now, preDeleteState: priorState);

      await _repository.save(deleted);
      await _cancelAlertsAndReload(id);
      return deleted;
    });
  }

  /// Restores a Deleted [Reminder] to its prior state; no-ops if no longer Deleted.
  Future<Reminder?> restoreReminder(String id) {
    return _enqueue(() async {
      final existing = await _repository.findById(id);
      if (existing == null || existing.state != ReminderState.deleted) {
        return existing;
      }
      final now = _clock.now();
      final restoredState = existing.preDeleteState ?? ReminderState.scheduled;
      final restoredNagAt = restoredState == ReminderState.due
          ? _computeInitialNextNagAt(
              nagConfig: existing.followUpNag,
              now: now,
              inQuietHours: _quietHours.isActiveAt(now),
            )
          : null;

      final restored = existing.copyWith(
        state: restoredState,
        clearDeletedAt: true,
        clearPreDeleteState: true,
        nextNagAt: restoredNagAt,
        clearNextNagAt: restoredNagAt == null,
        alarmRinging:
            restoredState == ReminderState.due &&
            existing.alertMode == AlertMode.alarm &&
            !_isAlarmDowngraded(existing.alertMode, now),
        updatedAt: now,
      );

      await _repository.save(restored);
      if (restored.state == ReminderState.scheduled ||
          restored.state == ReminderState.snoozed) {
        if (!restored.nextTriggerAt.isAfter(now)) {
          await _fireDueRemindersLocked(notify: false);
        } else {
          await _schedulePlatformTrigger(restored);
        }
      } else if (restored.state == ReminderState.due) {
        await _presentDueAlert(
          restored,
          silent: _isSilentDelivery(restored.alertMode, now),
        );
        if (restored.nextOccurrenceAt != null || restored.nextNagAt != null) {
          await _schedulePlatformTrigger(restored);
        }
      }
      await _reloadTimeline();
      notifyListeners();
      return await _repository.findById(id) ?? restored;
    });
  }

  /// Permanently deletes a [Reminder] from local SQLite storage.
  Future<void> permanentlyDeleteReminder(String id) {
    return _enqueue(() async {
      await _repository.deletePermanently(id);
      await _cancelAlertsAndReload(id);
    });
  }

  /// Permanently removes Deleted [Reminder] records older than 7 days.
  Future<int> cleanupExpiredDeletedReminders() {
    return _enqueue(_cleanupExpiredDeletedRemindersLocked);
  }

  Future<int> _cleanupExpiredDeletedRemindersLocked() async {
    final cutoff = _clock.now().subtract(
      const Duration(days: Reminder.trashRetentionDays),
    );
    return _repository.deleteExpiredSince(cutoff);
  }

  /// Loads Completed and Archived reminders alongside resolved Occurrences.
  Future<HistorySnapshot> loadHistory() async {
    final reminders = List<Reminder>.of(
      await _repository.listByStates([
        ReminderState.completed,
        ReminderState.archived,
      ]),
    )..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    final occurrences = await _repository.listResolvedOccurrences();
    final titles = await _repository.findTitlesByIds([
      ...reminders.map((r) => r.id),
      ...occurrences.map((o) => o.reminderId),
    ]);
    return HistorySnapshot(
      archivedOrCompletedReminders: reminders,
      completedOccurrences: occurrences,
      titlesByReminderId: titles,
    );
  }

  /// Loads Deleted [Reminder] items in Trash sorted newest-deleted first.
  Future<List<Reminder>> loadTrash() async {
    final deletedItems =
        List<Reminder>.of(
          await _repository.listByStates([ReminderState.deleted]),
        )..sort((a, b) {
          final bTime = b.deletedAt ?? b.updatedAt;
          final aTime = a.deletedAt ?? a.updatedAt;
          return bTime.compareTo(aTime);
        });
    return deletedItems;
  }

  Reminder _resetRuntimeAlerts(
    Reminder reminder,
    ReminderState targetState,
    DateTime now,
  ) {
    return reminder.copyWith(
      state: targetState,
      nagsSentCount: 0,
      clearNextNagAt: true,
      alarmRinging: false,
      updatedAt: now,
    );
  }

  Future<void> _cancelAlertsAndReload(String id) async {
    await _platformBridge.cancelTrigger(id);
    await _clearNotificationsAndAudio(id);
    await _reloadTimeline();
    notifyListeners();
  }

  /// Recomputes `wall_clock` triggers when the device timezone offset changes.
  Future<void> handleTimezoneChanged() {
    return _enqueue(() async {
      final newOffsetMinutes = _clock.utcOffset.inMinutes;
      final active = await _repository.listByStates([
        ReminderState.scheduled,
        ReminderState.snoozed,
        ReminderState.due,
      ]);
      var changed = false;

      for (final reminder in active) {
        if (reminder.utcOffsetMinutes == newOffsetMinutes) {
          continue;
        }
        final delta = Duration(
          minutes: newOffsetMinutes - reminder.utcOffsetMinutes,
        );
        final updatedRule =
            reminder.timezoneAnchor == TimezoneAnchor.wallClock &&
                reminder.scheduleRule?.endAt != null
            ? reminder.scheduleRule!.copyWith(
                endAt: reminder.scheduleRule!.endAt!.subtract(delta),
              )
            : reminder.scheduleRule;
        final updated = reminder.timezoneAnchor == TimezoneAnchor.wallClock
            ? reminder.copyWith(
                scheduledAt: reminder.scheduledAt.subtract(delta),
                nextOccurrenceAt: reminder.nextOccurrenceAt?.subtract(delta),
                scheduleRule: updatedRule,
                utcOffsetMinutes: newOffsetMinutes,
                updatedAt: _clock.now(),
              )
            : reminder.copyWith(
                utcOffsetMinutes: newOffsetMinutes,
                updatedAt: _clock.now(),
              );

        await _repository.save(updated);
        if (reminder.timezoneAnchor == TimezoneAnchor.wallClock &&
            (updated.state == ReminderState.scheduled ||
                updated.nextOccurrenceAt != null ||
                updated.nextNagAt != null)) {
          await _schedulePlatformTrigger(updated);
        }
        changed = true;
      }

      if (changed) {
        await _reloadTimeline();
        notifyListeners();
      }
    });
  }

  DateTime? _computeNagAfterEdit(
    Reminder existing,
    FollowUpNagConfig? nextNagConfig,
    DateTime now,
  ) {
    if (nextNagConfig == null ||
        existing.nagsSentCount >= nextNagConfig.maxCount) {
      return null;
    }
    if (existing.nextNagAt != null) {
      return existing.nextNagAt;
    }
    return _computeInitialNextNagAt(
      nagConfig: nextNagConfig,
      now: now,
      inQuietHours: _quietHours.isActiveAt(now),
    );
  }

  bool _isAlarmDowngraded(AlertMode mode, DateTime now) {
    return _quietHours.isActiveAt(now) &&
        mode == AlertMode.alarm &&
        _quietHours.alarmBehavior == QuietAlarmBehavior.downgradeToSilent;
  }

  bool _isSilentDelivery(AlertMode mode, DateTime now) {
    if (!_quietHours.isActiveAt(now)) {
      return false;
    }
    if (mode == AlertMode.alarm) {
      return _quietHours.alarmBehavior == QuietAlarmBehavior.downgradeToSilent;
    }
    return _quietHours.normalAndNagBehavior ==
        QuietNormalAndNagBehavior.postSilentlyAndPauseNags;
  }

  Future<Reminder> _persistAndScheduleNew(Reminder reminder) async {
    await _repository.save(reminder);
    await _schedulePlatformTrigger(reminder);
    await _reloadTimeline();
    notifyListeners();
    return reminder;
  }

  Future<Reminder> _saveUpdatedReminder(Reminder updated, DateTime now) async {
    await _repository.save(updated);
    await _clearNotificationsAndAudio(updated.id);
    if (updated.state == ReminderState.scheduled) {
      await _schedulePlatformTrigger(updated);
    } else {
      await _platformBridge.cancelTrigger(updated.id);
      await _presentDueAlert(
        updated,
        silent: _isSilentDelivery(updated.alertMode, now),
      );
      if (updated.nextNagAt != null) {
        await _schedulePlatformTrigger(updated);
      }
    }
    await _reloadTimeline();
    notifyListeners();
    return updated;
  }

  Future<void> _triggerScheduledOrSnoozed(
    Reminder reminder,
    DateTime now,
  ) async {
    final inQuietHours = _quietHours.isActiveAt(now);

    if (inQuietHours && reminder.alertMode == AlertMode.normal) {
      switch (_quietHours.normalAndNagBehavior) {
        case QuietNormalAndNagBehavior.deferToEnd:
          await _deferTriggerToQuietEnd(reminder, now);
          return;
        case QuietNormalAndNagBehavior.skip:
          await _skipQuietOccurrence(reminder, now);
          return;
        case QuietNormalAndNagBehavior.postSilentlyAndPauseNags:
          break;
      }
    }

    final silentDelivery = _isSilentDelivery(reminder.alertMode, now);
    final downgradeAlarm = _isAlarmDowngraded(reminder.alertMode, now);
    final initialNextNagAt = _computeInitialNextNagAt(
      nagConfig: reminder.followUpNag,
      now: now,
      inQuietHours: inQuietHours,
    );

    if (reminder.kind == ReminderKind.recurring &&
        reminder.scheduleRule != null &&
        reminder.state != ReminderState.snoozed) {
      await _fireInitialRecurringOccurrence(
        reminder,
        now,
        silent: silentDelivery,
        alarmRinging: reminder.alertMode == AlertMode.alarm && !downgradeAlarm,
        nextNagAt: initialNextNagAt,
      );
      return;
    }

    final fired = reminder.copyWith(
      state: ReminderState.due,
      clearSnoozedUntil: true,
      missedCount: reminder.missedCount > 0 ? reminder.missedCount : 1,
      nagsSentCount: 0,
      nextNagAt: initialNextNagAt,
      clearNextNagAt: initialNextNagAt == null,
      alarmRinging: reminder.alertMode == AlertMode.alarm && !downgradeAlarm,
      updatedAt: now,
    );
    await _repository.save(fired);
    await _presentDueAlert(fired, silent: silentDelivery);
    if (fired.nextOccurrenceAt != null || initialNextNagAt != null) {
      await _schedulePlatformTrigger(fired);
    }
  }

  Future<void> _deferTriggerToQuietEnd(Reminder reminder, DateTime now) async {
    final wakeAt = _quietHours.nextEndAfter(now);
    if (reminder.state == ReminderState.snoozed) {
      final deferred = reminder.copyWith(snoozedUntil: wakeAt, updatedAt: now);
      await _repository.save(deferred);
      await _schedulePlatformTrigger(deferred);
      return;
    }

    // Preserve Fixed Clock alignment by pre-computing nextOccurrenceAt past wakeAt.
    DateTime? alignedNext;
    var updatedRule = reminder.scheduleRule;
    if (reminder.kind == ReminderKind.recurring &&
        updatedRule != null &&
        updatedRule.anchorMode == AnchorMode.fixedClock) {
      final progression = _advanceCoalescedSlots(
        startSlot: reminder.scheduledAt,
        rule: updatedRule,
        initialMissed: 1,
        initialIssued: updatedRule.issuedOccurrences + 1,
        now: wakeAt,
      );
      alignedNext = progression.nextFutureSlot;
      updatedRule = updatedRule.copyWith(
        issuedOccurrences: progression.issuedCount,
      );
    }

    final deferred = reminder.copyWith(
      scheduledAt: wakeAt,
      nextOccurrenceAt: alignedNext,
      clearNextOccurrenceAt: alignedNext == null,
      scheduleRule: updatedRule,
      updatedAt: now,
    );
    await _repository.save(deferred);
    await _schedulePlatformTrigger(deferred);
  }

  DateTime? _computeInitialNextNagAt({
    required FollowUpNagConfig? nagConfig,
    required DateTime now,
    required bool inQuietHours,
  }) {
    if (nagConfig == null || nagConfig.maxCount <= 0) {
      return null;
    }
    if (inQuietHours &&
        _quietHours.normalAndNagBehavior != QuietNormalAndNagBehavior.skip) {
      return _quietHours.nextEndAfter(now);
    }
    return now.add(Duration(minutes: nagConfig.intervalMinutes));
  }

  Future<void> _skipQuietOccurrence(Reminder reminder, DateTime now) async {
    if (reminder.kind == ReminderKind.recurring &&
        reminder.scheduleRule != null) {
      final rule = reminder.scheduleRule!;
      var cursor = reminder.nextOccurrenceAt ?? reminder.scheduledAt;
      var issued = reminder.state == ReminderState.snoozed
          ? rule.issuedOccurrences
          : rule.issuedOccurrences + 1;
      DateTime? nextAwake;

      if (reminder.state == ReminderState.snoozed &&
          reminder.nextOccurrenceAt != null &&
          !_quietHours.isActiveAt(reminder.nextOccurrenceAt!) &&
          reminder.nextOccurrenceAt!.isAfter(now)) {
        nextAwake = reminder.nextOccurrenceAt;
      } else {
        while (true) {
          final candidate = ScheduleCalculator.computeNextTrigger(
            anchorTime: cursor,
            rule: rule,
            totalIssuedCount: issued,
          );
          if (candidate == null) {
            nextAwake = null;
            break;
          }
          if (_quietHours.isActiveAt(candidate) || !candidate.isAfter(now)) {
            issued += 1;
            cursor = candidate;
            continue;
          }
          nextAwake = candidate;
          break;
        }
      }

      if (nextAwake == null) {
        await _persistCompleted(
          reminder.copyWith(
            scheduleRule: rule.copyWith(issuedOccurrences: issued),
          ),
          now,
        );
      } else {
        final rescheduled = reminder.copyWith(
          state: ReminderState.scheduled,
          clearSnoozedUntil: true,
          clearNextOccurrenceAt: true,
          missedCount: 0,
          nagsSentCount: 0,
          clearNextNagAt: true,
          alarmRinging: false,
          scheduledAt: nextAwake,
          scheduleRule: rule.copyWith(issuedOccurrences: issued),
          updatedAt: now,
        );
        await _repository.save(rescheduled);
        await _schedulePlatformTrigger(rescheduled);
      }
      return;
    }

    await _persistCompleted(reminder, now);
  }

  Future<bool> _evaluateFollowUpNag(Reminder reminder, DateTime now) async {
    final nag = reminder.followUpNag;
    final nextNag = reminder.nextNagAt;
    if (nag == null ||
        nextNag == null ||
        nextNag.isAfter(now) ||
        reminder.nagsSentCount >= nag.maxCount) {
      return false;
    }

    if (_quietHours.isActiveAt(now)) {
      DateTime nextTarget;
      if (_quietHours.normalAndNagBehavior == QuietNormalAndNagBehavior.skip) {
        var candidate = nextNag.add(Duration(minutes: nag.intervalMinutes));
        while (!candidate.isAfter(now) || _quietHours.isActiveAt(candidate)) {
          candidate = candidate.add(Duration(minutes: nag.intervalMinutes));
        }
        nextTarget = candidate;
      } else {
        nextTarget = _quietHours.nextEndAfter(now);
      }
      final updated = reminder.copyWith(nextNagAt: nextTarget, updatedAt: now);
      await _repository.save(updated);
      await _schedulePlatformTrigger(updated);
      return true;
    }

    await _platformBridge.sendFollowUpNag(
      _buildDuePayload(reminder, alertMode: AlertMode.normal, silent: false),
    );

    final nextSentCount = reminder.nagsSentCount + 1;
    final hasMoreNags = nextSentCount < nag.maxCount;
    final followingNagAt = hasMoreNags
        ? now.add(Duration(minutes: nag.intervalMinutes))
        : null;

    final updated = reminder.copyWith(
      nagsSentCount: nextSentCount,
      nextNagAt: followingNagAt,
      clearNextNagAt: !hasMoreNags,
      updatedAt: now,
    );
    await _repository.save(updated);
    if (updated.nextOccurrenceAt != null || followingNagAt != null) {
      await _schedulePlatformTrigger(updated);
    }
    return true;
  }

  Future<void> _fireInitialRecurringOccurrence(
    Reminder reminder,
    DateTime now, {
    required bool silent,
    required bool alarmRinging,
    DateTime? nextNagAt,
  }) async {
    final rule = reminder.scheduleRule!;
    final firedSlot = reminder.scheduledAt;

    late final int missedCount;
    late final int issuedCount;
    late final DateTime? nextFutureSlot;

    // If Quiet Hours deferToEnd already advanced Fixed Clock nextOccurrenceAt, preserve it.
    if (reminder.nextOccurrenceAt != null &&
        reminder.nextOccurrenceAt!.isAfter(now)) {
      missedCount = 1;
      issuedCount = rule.issuedOccurrences;
      nextFutureSlot = reminder.nextOccurrenceAt;
    } else {
      final progression = _advanceCoalescedSlots(
        startSlot: firedSlot,
        rule: rule,
        initialMissed: 1,
        initialIssued: rule.issuedOccurrences + 1,
        now: now,
      );
      missedCount = progression.missedCount;
      issuedCount = progression.issuedCount;
      nextFutureSlot = progression.nextFutureSlot;
    }

    await _repository.saveOccurrence(
      Occurrence(
        id: generateUuidV4(),
        reminderId: reminder.id,
        scheduledFor: firedSlot,
        firedAt: now,
        missedCount: missedCount,
      ),
    );

    final updatedRule = rule.copyWith(issuedOccurrences: issuedCount);
    final fired = reminder.copyWith(
      state: ReminderState.due,
      clearSnoozedUntil: true,
      missedCount: missedCount,
      scheduledAt: firedSlot,
      nextOccurrenceAt: nextFutureSlot,
      clearNextOccurrenceAt: nextFutureSlot == null,
      nagsSentCount: 0,
      nextNagAt: nextNagAt,
      clearNextNagAt: nextNagAt == null,
      alarmRinging: alarmRinging,
      scheduleRule: updatedRule,
      updatedAt: now,
    );
    await _repository.save(fired);
    await _presentDueAlert(fired, silent: silent);
    if (nextFutureSlot != null || nextNagAt != null) {
      await _schedulePlatformTrigger(fired);
    }
  }

  Future<bool> _coalesceDueOrSnoozedRecurring(
    Reminder reminder,
    DateTime now, {
    bool suppressNotification = false,
  }) async {
    final rule = reminder.scheduleRule;
    final nextSlot = reminder.nextOccurrenceAt;
    if (reminder.kind != ReminderKind.recurring ||
        rule == null ||
        rule.anchorMode != AnchorMode.fixedClock ||
        nextSlot == null ||
        nextSlot.isAfter(now)) {
      return false;
    }

    final inQuietHours = _quietHours.isActiveAt(now);
    if (inQuietHours && reminder.alertMode == AlertMode.normal) {
      if (_quietHours.normalAndNagBehavior ==
          QuietNormalAndNagBehavior.deferToEnd) {
        final wakeAt = _quietHours.nextEndAfter(now);
        final deferred = reminder.copyWith(
          nextOccurrenceAt: wakeAt,
          updatedAt: now,
        );
        await _repository.save(deferred);
        await _schedulePlatformTrigger(deferred);
        return true;
      }
      if (_quietHours.normalAndNagBehavior == QuietNormalAndNagBehavior.skip) {
        final progression = _advanceCoalescedSlots(
          startSlot: nextSlot,
          rule: rule,
          initialMissed: reminder.missedCount,
          initialIssued: rule.issuedOccurrences + 1,
          now: now,
          skipQuietHours: true,
        );
        final updated = reminder.copyWith(
          nextOccurrenceAt: progression.nextFutureSlot,
          clearNextOccurrenceAt: progression.nextFutureSlot == null,
          scheduleRule: rule.copyWith(
            issuedOccurrences: progression.issuedCount,
          ),
          updatedAt: now,
        );
        await _repository.save(updated);
        if (progression.nextFutureSlot != null) {
          await _schedulePlatformTrigger(updated);
        }
        return true;
      }
    }

    final progression = _advanceCoalescedSlots(
      startSlot: nextSlot,
      rule: rule,
      initialMissed: reminder.missedCount + 1,
      initialIssued: rule.issuedOccurrences + 1,
      now: now,
    );

    final open = await _repository.findOpenOccurrence(reminder.id);
    if (open != null) {
      await _repository.saveOccurrence(
        open.copyWith(missedCount: progression.missedCount),
      );
    }

    final updatedRule = rule.copyWith(
      issuedOccurrences: progression.issuedCount,
    );
    final coalesced = reminder.copyWith(
      missedCount: progression.missedCount,
      nextOccurrenceAt: progression.nextFutureSlot,
      clearNextOccurrenceAt: progression.nextFutureSlot == null,
      scheduleRule: updatedRule,
      updatedAt: now,
    );
    await _repository.save(coalesced);
    if (!suppressNotification) {
      await _presentDueAlert(
        coalesced,
        silent: _isSilentDelivery(coalesced.alertMode, now),
      );
    }
    if (coalesced.state == ReminderState.due &&
        (progression.nextFutureSlot != null || coalesced.nextNagAt != null)) {
      await _schedulePlatformTrigger(coalesced);
    }
    return true;
  }

  ({int missedCount, int issuedCount, DateTime? nextFutureSlot})
  _advanceCoalescedSlots({
    required DateTime startSlot,
    required ScheduleRule rule,
    required int initialMissed,
    required int initialIssued,
    required DateTime now,
    bool skipQuietHours = false,
  }) {
    if (rule.anchorMode != AnchorMode.fixedClock) {
      return (
        missedCount: initialMissed,
        issuedCount: initialIssued,
        nextFutureSlot: null,
      );
    }

    var cursor = startSlot;
    var missed = initialMissed;
    var issued = initialIssued;
    DateTime? nextFuture;

    while (true) {
      final candidate = ScheduleCalculator.computeNextTrigger(
        anchorTime: cursor,
        rule: rule,
        totalIssuedCount: issued,
      );
      if (candidate == null) {
        nextFuture = null;
        break;
      }
      if (!candidate.isAfter(now) ||
          (skipQuietHours && _quietHours.isActiveAt(candidate))) {
        if (!skipQuietHours) {
          missed += 1;
        }
        issued += 1;
        cursor = candidate;
        continue;
      }
      nextFuture = candidate;
      break;
    }

    return (
      missedCount: missed,
      issuedCount: issued,
      nextFutureSlot: nextFuture,
    );
  }

  Future<Reminder> _completeRecurringOccurrence(
    Reminder existing,
    DateTime now,
  ) async {
    final rule = existing.scheduleRule!;
    final open = await _repository.findOpenOccurrence(existing.id);
    var updatedRule = rule;

    if (open != null) {
      await _repository.saveOccurrence(
        open.copyWith(
          resolvedAt: now,
          resolution: OccurrenceResolution.completed,
        ),
      );
    } else {
      updatedRule = rule.copyWith(
        issuedOccurrences: rule.issuedOccurrences + 1,
      );
      await _repository.saveOccurrence(
        Occurrence(
          id: generateUuidV4(),
          reminderId: existing.id,
          scheduledFor: existing.scheduledAt,
          firedAt: now,
          resolvedAt: now,
          resolution: OccurrenceResolution.completed,
          missedCount: 1,
        ),
      );
    }

    DateTime? nextTrigger;
    if (updatedRule.anchorMode == AnchorMode.afterCompletion) {
      nextTrigger = ScheduleCalculator.computeNextTrigger(
        anchorTime: now,
        rule: updatedRule,
        totalIssuedCount: updatedRule.issuedOccurrences,
      );
    } else if (existing.state == ReminderState.scheduled) {
      nextTrigger = ScheduleCalculator.computeNextTrigger(
        anchorTime: existing.scheduledAt,
        rule: updatedRule,
        totalIssuedCount: updatedRule.issuedOccurrences,
      );
    } else {
      nextTrigger = existing.nextOccurrenceAt;
    }

    await _clearNotificationsAndAudio(existing.id);
    if (nextTrigger == null) {
      final completed = await _persistCompleted(
        existing.copyWith(scheduleRule: updatedRule),
        now,
      );
      await _reloadTimeline();
      notifyListeners();
      return completed;
    }

    final rescheduled = existing.copyWith(
      state: ReminderState.scheduled,
      clearSnoozedUntil: true,
      clearNextOccurrenceAt: true,
      missedCount: 0,
      nagsSentCount: 0,
      clearNextNagAt: true,
      alarmRinging: false,
      scheduledAt: nextTrigger,
      scheduleRule: updatedRule,
      updatedAt: now,
    );
    await _repository.save(rescheduled);
    await _schedulePlatformTrigger(rescheduled);
    await _reloadTimeline();
    notifyListeners();
    return rescheduled;
  }

  Future<Reminder> _persistCompleted(Reminder reminder, DateTime now) async {
    final completed = reminder.copyWith(
      state: ReminderState.completed,
      clearSnoozedUntil: true,
      clearNextOccurrenceAt: true,
      missedCount: 0,
      nagsSentCount: 0,
      clearNextNagAt: true,
      alarmRinging: false,
      updatedAt: now,
    );
    await _repository.save(completed);
    await _platformBridge.cancelTrigger(reminder.id);
    return completed;
  }

  Future<Reminder> _requireReminder(String id) async {
    final existing = await _repository.findById(id);
    if (existing == null) {
      throw StateError('Reminder $id not found');
    }
    return existing;
  }

  String _validateTitle(String title) {
    final trimmed = title.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError('Reminder title must not be empty');
    }
    return trimmed;
  }

  Future<void> _reloadTimeline() async {
    _timelineReminders = await _repository.listByStates([
      ReminderState.due,
      ReminderState.scheduled,
      ReminderState.snoozed,
    ]);
  }

  Future<void> _schedulePlatformTrigger(Reminder reminder) {
    return _platformBridge.scheduleTrigger(
      PlatformTriggerRequest(
        reminderId: reminder.id,
        title: reminder.title,
        triggerAt: reminder.nextTriggerAt,
        alertMode: reminder.alertMode,
        sticky: reminder.sticky,
        maskOnLockScreen: _preferences.maskLockScreen,
        chimeId: _preferences.selectedChime.storageKey,
        vibrationOnly: _preferences.vibrationOnly,
      ),
    );
  }

  DueNotificationPayload _buildDuePayload(
    Reminder reminder, {
    AlertMode? alertMode,
    required bool silent,
  }) {
    return DueNotificationPayload(
      reminderId: reminder.id,
      title: reminder.title,
      alertMode: alertMode ?? reminder.alertMode,
      sticky: reminder.sticky,
      missedCount: reminder.missedCount > 0 ? reminder.missedCount : 1,
      silent: silent,
      maskOnLockScreen: _preferences.maskLockScreen,
      chimeId: _preferences.selectedChime.storageKey,
      vibrationOnly: _preferences.vibrationOnly,
    );
  }

  Future<void> _presentDueAlert(
    Reminder reminder, {
    required bool silent,
  }) async {
    _presentedIdsRecorder?.add(reminder.id);
    if (_suppressedAlertReminderId == reminder.id) {
      return;
    }
    final payload = _buildDuePayload(reminder, silent: silent);
    if (reminder.sticky) {
      await _platformBridge.showStickyNotification(payload);
    } else if (reminder.alertMode == AlertMode.normal || silent) {
      await _platformBridge.showNormalNotification(payload);
    }
    if (reminder.alertMode == AlertMode.alarm && !silent) {
      await _platformBridge.startAlarmAlert(payload);
    }
  }

  Future<void> _clearNotificationsAndAudio(String reminderId) async {
    await _platformBridge.stopAlarmAlert(reminderId);
    await _platformBridge.cancelNotification(reminderId);
  }

  String? _normalizeOptionalText(String? input) {
    final trimmed = input?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      return null;
    }
    return trimmed;
  }
}
