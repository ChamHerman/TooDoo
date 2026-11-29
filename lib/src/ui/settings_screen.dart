import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../application/backup_service.dart';
import '../application/reminder_coordinator.dart';
import '../data/assistant_http_client.dart';
import '../domain/app_preferences.dart';
import '../domain/byok_config.dart';
import '../domain/reminder.dart';
import 'health_check_banner.dart';
import 'quiet_hours_sheet.dart';
import 'retro_controls.dart';
import 'toodoo_theme.dart';

/// Low-glare settings screen for retro palettes, defaults, privacy, Health Check, and backup.
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key, required this.coordinator});

  final ReminderCoordinator coordinator;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  late final TextEditingController _nagMaxController;
  late final TextEditingController _byokBaseUrlController;
  late final TextEditingController _byokApiKeyController;
  late final TextEditingController _byokModelController;
  late final TextEditingController _byokHeadersController;
  late ByokPreset _byokPreset;
  late ByokConfig _lastSyncedByokConfig;
  bool _obscureByokKey = true;
  bool _byokTesting = false;
  bool _byokSaving = false;
  ByokProbeResult? _byokProbeResult;
  String? _nagMaxError;
  String? _exportedJson;

  @override
  void initState() {
    super.initState();
    _nagMaxController = TextEditingController(
      text: widget.coordinator.preferences.defaultFollowUpNagMaxCount
          .toString(),
    );
    final byok = widget.coordinator.byokConfig;
    final creds = widget.coordinator.byokCredentials;
    _lastSyncedByokConfig = byok;
    _byokPreset = byok.preset;
    _byokBaseUrlController = TextEditingController(text: byok.baseUrl);
    _byokApiKeyController = TextEditingController(text: creds.apiKey);
    _byokModelController = TextEditingController(text: byok.model);
    _byokHeadersController = TextEditingController(
      text: creds.formatCustomHeadersText(),
    );
    widget.coordinator.addListener(_syncExternalByokChanges);
  }

  @override
  void dispose() {
    widget.coordinator.removeListener(_syncExternalByokChanges);
    _nagMaxController.dispose();
    _byokBaseUrlController.dispose();
    _byokApiKeyController.dispose();
    _byokModelController.dispose();
    _byokHeadersController.dispose();
    super.dispose();
  }

  void _syncExternalByokChanges() {
    final latest = widget.coordinator.byokConfig;
    if (!mounted || latest == _lastSyncedByokConfig) {
      return;
    }
    _lastSyncedByokConfig = latest;
    setState(() {
      _byokPreset = latest.preset;
      _byokBaseUrlController.text = latest.baseUrl;
      _byokModelController.text = latest.model;
      _byokProbeResult = null;
    });
  }

  Future<void> _patchPrefs(
    AppPreferences Function(AppPreferences current) transform,
  ) async {
    if (_exportedJson != null) {
      setState(() => _exportedJson = null);
    }
    await widget.coordinator.updatePreferences(
      transform(widget.coordinator.preferences),
    );
  }

  void _handleNagMaxChanged(String raw) {
    final parsed = int.tryParse(raw.trim());
    if (parsed == null || parsed < 1) {
      setState(() => _nagMaxError = 'Enter an integer of 1 or more');
      return;
    }
    if (_nagMaxError != null) {
      setState(() => _nagMaxError = null);
    }
    _patchPrefs((p) => p.copyWith(defaultFollowUpNagMaxCount: parsed));
  }

  Future<void> _generateExport() async {
    final jsonText = await widget.coordinator.exportBackupJson();
    if (!mounted) {
      return;
    }
    setState(() => _exportedJson = jsonText);
  }

  Future<void> _copyExport() async {
    final jsonText = _exportedJson;
    if (jsonText == null) {
      return;
    }
    await Clipboard.setData(ClipboardData(text: jsonText));
    if (!mounted) {
      return;
    }
    showRetroSnackBar(context, 'Backup JSON copied');
  }

  Future<void> _openImportDialog() async {
    final imported = await showDialog<bool>(
      context: context,
      builder: (_) => _ImportBackupDialog(coordinator: widget.coordinator),
    );
    if (imported == true && mounted) {
      _nagMaxController.text = widget
          .coordinator
          .preferences
          .defaultFollowUpNagMaxCount
          .toString();
      final byok = widget.coordinator.byokConfig;
      _lastSyncedByokConfig = byok;
      setState(() {
        _nagMaxError = null;
        _exportedJson = null;
        _byokPreset = byok.preset;
        _byokBaseUrlController.text = byok.baseUrl;
        _byokModelController.text = byok.model;
        _byokProbeResult = null;
      });
      showRetroSnackBar(context, 'Backup restored cleanly');
    }
  }

  void _selectByokPreset(ByokPreset preset) {
    setState(() {
      _byokPreset = preset;
      if (preset != ByokPreset.custom) {
        _byokBaseUrlController.text = preset.defaultBaseUrl;
        _byokModelController.text = preset.defaultModel;
      }
      _byokProbeResult = null;
    });
  }

  void _handleByokEndpointEdited() {
    setState(() {
      if (_byokPreset != ByokPreset.custom) {
        final urlMatches =
            _byokBaseUrlController.text.trim() == _byokPreset.defaultBaseUrl;
        final modelMatches =
            _byokModelController.text.trim() == _byokPreset.defaultModel;
        if (!urlMatches || !modelMatches) {
          _byokPreset = ByokPreset.custom;
        }
      }
      _byokProbeResult = null;
    });
  }

  ByokConfig _buildDraftByokConfig() => ByokConfig(
    preset: _byokPreset,
    baseUrl: _byokBaseUrlController.text.trim(),
    model: _byokModelController.text.trim(),
  );

  ByokCredentials _buildDraftByokCredentials() {
    final headers = ByokCredentials.parseCustomHeadersText(
      _byokHeadersController.text,
    );
    return ByokCredentials(
      apiKey: _byokApiKeyController.text.trim(),
      customHeaders: headers,
    );
  }

  ByokCredentials _rawSecretsForSanitization() {
    final lines = _byokHeadersController.text.split('\n');
    final rawHeaderValues = <String, String>{};
    for (var i = 0; i < lines.length; i++) {
      final idx = lines[i].indexOf(':');
      if (idx > 0) {
        rawHeaderValues['h$i'] = lines[i].substring(idx + 1).trim();
      }
    }
    return ByokCredentials(
      apiKey: _byokApiKeyController.text.trim(),
      customHeaders: rawHeaderValues,
    );
  }

  Future<void> _saveByokSettings() async {
    if (_byokSaving) return;
    setState(() {
      _byokSaving = true;
      _byokProbeResult = null;
    });
    try {
      final creds = _buildDraftByokCredentials();
      await widget.coordinator.saveByokSettings(
        config: _buildDraftByokConfig(),
        credentials: creds,
      );
      if (!mounted) return;
      _lastSyncedByokConfig = widget.coordinator.byokConfig;
      setState(() {
        _byokSaving = false;
        _byokProbeResult = const ByokProbeResult(
          ok: true,
          message: 'BYOK endpoint saved; secrets stored strictly in Keystore.',
        );
      });
    } on ArgumentError catch (err) {
      if (!mounted) return;
      setState(() {
        _byokSaving = false;
        _byokProbeResult = ByokProbeResult(
          ok: false,
          message: err.message?.toString() ?? 'Check BYOK settings.',
        );
      });
    } on Object catch (err) {
      if (!mounted) return;
      final cleaned = sanitizeSecretText(
        err.toString(),
        credentials: _rawSecretsForSanitization(),
      );
      setState(() {
        _byokSaving = false;
        _byokProbeResult = ByokProbeResult(
          ok: false,
          message: 'Could not save BYOK settings: $cleaned',
        );
      });
    }
  }

  Future<void> _clearByokSecrets() async {
    await widget.coordinator.clearByokCredentials();
    if (!mounted) return;
    setState(() {
      _byokApiKeyController.clear();
      _byokHeadersController.clear();
      _byokProbeResult = const ByokProbeResult(
        ok: true,
        message: 'Stored BYOK secrets wiped from Secure Storage.',
      );
    });
  }

  Future<void> _testByokConnection() async {
    if (_byokTesting) return;
    setState(() {
      _byokTesting = true;
      _byokProbeResult = null;
    });
    try {
      final creds = _buildDraftByokCredentials();
      final result = await widget.coordinator.testByokConnection(
        draftConfig: _buildDraftByokConfig(),
        draftCredentials: creds,
      );
      if (!mounted) return;
      setState(() {
        _byokProbeResult = result;
      });
    } on ArgumentError catch (err) {
      if (!mounted) return;
      setState(() {
        _byokProbeResult = ByokProbeResult(
          ok: false,
          message: err.message?.toString() ?? 'Invalid BYOK setting.',
        );
      });
    } on Object catch (err) {
      if (!mounted) return;
      final cleaned = sanitizeSecretText(
        err.toString(),
        credentials: _rawSecretsForSanitization(),
      );
      setState(() {
        _byokProbeResult = ByokProbeResult(
          ok: false,
          message: 'Connection test failed: $cleaned',
        );
      });
    } finally {
      if (mounted && _byokTesting) {
        setState(() {
          _byokTesting = false;
        });
      }
    }
  }

  void _openQuietHours() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => QuietHoursSheet(coordinator: widget.coordinator),
    );
  }

  @override
  Widget build(BuildContext context) {
    final coordinator = widget.coordinator;
    return Scaffold(
      backgroundColor: TooDooColors.canvas,
      appBar: AppBar(
        backgroundColor: TooDooColors.canvas,
        elevation: 0,
        title: Text(
          'SETTINGS',
          style: TooDooTheme.monoNumeric.copyWith(
            fontSize: 15,
            fontWeight: FontWeight.w700,
            letterSpacing: 1.8,
          ),
        ),
        bottom: const PreferredSize(
          preferredSize: Size.fromHeight(1),
          child: Divider(height: 1, thickness: 1, color: TooDooColors.border),
        ),
      ),
      body: ListenableBuilder(
        listenable: coordinator,
        builder: (context, _) {
          final prefs = coordinator.preferences;
          final health = coordinator.healthCheckStatus;
          final accent = Theme.of(context).colorScheme.primary;

          return SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (!health.isHealthy) ...[
                  HealthCheckBanner(
                    status: health,
                    onOpenIssue: coordinator.openHealthCheckSetting,
                  ),
                  const SizedBox(height: 16),
                ],
                _PaletteSection(
                  prefs: prefs,
                  accent: accent,
                  onSelectPalette: (palette) =>
                      _patchPrefs((p) => p.copyWith(palette: palette)),
                ),
                const SizedBox(height: 18),
                _DefaultsSection(
                  prefs: prefs,
                  accent: accent,
                  nagMaxController: _nagMaxController,
                  nagMaxError: _nagMaxError,
                  onSelectAlertMode: (mode) =>
                      _patchPrefs((p) => p.copyWith(defaultAlertMode: mode)),
                  onToggleNormalSticky: (value) => _patchPrefs(
                    (p) => p.copyWith(defaultStickyForNormal: value),
                  ),
                  onToggleAlarmSticky: (value) => _patchPrefs(
                    (p) => p.copyWith(defaultStickyForAlarm: value),
                  ),
                  onNagMaxChanged: _handleNagMaxChanged,
                ),
                const SizedBox(height: 18),
                _AudioPrivacySection(
                  prefs: prefs,
                  accent: accent,
                  quietHoursEnabled: coordinator.quietHours.enabled,
                  onSelectChime: (chime) =>
                      _patchPrefs((p) => p.copyWith(selectedChime: chime)),
                  onToggleVibrationOnly: (value) =>
                      _patchPrefs((p) => p.copyWith(vibrationOnly: value)),
                  onToggleMaskLockScreen: (value) =>
                      _patchPrefs((p) => p.copyWith(maskLockScreen: value)),
                  onOpenQuietHours: _openQuietHours,
                ),
                const SizedBox(height: 18),
                _ByokSection(
                  accent: accent,
                  preset: _byokPreset,
                  baseUrlController: _byokBaseUrlController,
                  apiKeyController: _byokApiKeyController,
                  modelController: _byokModelController,
                  headersController: _byokHeadersController,
                  obscureKey: _obscureByokKey,
                  saving: _byokSaving,
                  testing: _byokTesting,
                  probeResult: _byokProbeResult,
                  onSelectPreset: _selectByokPreset,
                  onEndpointChanged: _handleByokEndpointEdited,
                  onToggleObscureKey: () =>
                      setState(() => _obscureByokKey = !_obscureByokKey),
                  onSave: _saveByokSettings,
                  onClearSecrets: _clearByokSecrets,
                  onTestConnection: _testByokConnection,
                ),
                const SizedBox(height: 18),
                _BackupSection(
                  accent: accent,
                  exportedJson: _exportedJson,
                  onExport: _generateExport,
                  onImport: _openImportDialog,
                  onCopy: _copyExport,
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _PaletteSection extends StatelessWidget {
  const _PaletteSection({
    required this.prefs,
    required this.accent,
    required this.onSelectPalette,
  });

  final AppPreferences prefs;
  final Color accent;
  final ValueChanged<RetroPalette> onSelectPalette;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SectionTitle('RETRO PALETTE', accent: accent),
        const SizedBox(height: 8),
        RetroSurfaceCard(
          child: Row(
            children: [
              for (var i = 0; i < RetroPalette.values.length; i++) ...[
                if (i > 0) const SizedBox(width: 8),
                Expanded(
                  child: RetroTogglePill(
                    key: Key('palette_${RetroPalette.values[i].storageKey}'),
                    label: RetroPalette.values[i].label,
                    selected: prefs.palette == RetroPalette.values[i],
                    activeColor: Color(RetroPalette.values[i].accentArgb),
                    onTap: () => onSelectPalette(RetroPalette.values[i]),
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _DefaultsSection extends StatelessWidget {
  const _DefaultsSection({
    required this.prefs,
    required this.accent,
    required this.nagMaxController,
    required this.nagMaxError,
    required this.onSelectAlertMode,
    required this.onToggleNormalSticky,
    required this.onToggleAlarmSticky,
    required this.onNagMaxChanged,
  });

  final AppPreferences prefs;
  final Color accent;
  final TextEditingController nagMaxController;
  final String? nagMaxError;
  final ValueChanged<AlertMode> onSelectAlertMode;
  final ValueChanged<bool> onToggleNormalSticky;
  final ValueChanged<bool> onToggleAlarmSticky;
  final ValueChanged<String> onNagMaxChanged;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SectionTitle('NEW REMINDER DEFAULTS', accent: accent),
        const SizedBox(height: 8),
        RetroSurfaceCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: RetroTogglePill(
                      key: const Key('default_alert_normal'),
                      label: 'Default: Normal',
                      selected: prefs.defaultAlertMode == AlertMode.normal,
                      activeColor: accent,
                      onTap: () => onSelectAlertMode(AlertMode.normal),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: RetroTogglePill(
                      key: const Key('default_alert_alarm'),
                      label: 'Default: Alarm',
                      selected: prefs.defaultAlertMode == AlertMode.alarm,
                      activeColor: TooDooColors.urgencyCoral,
                      onTap: () => onSelectAlertMode(AlertMode.alarm),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              RetroSwitchCard(
                switchKey: const Key('default_sticky_normal_switch'),
                label: 'Sticky default (Normal)',
                value: prefs.defaultStickyForNormal,
                activeColor: accent,
                onChanged: onToggleNormalSticky,
              ),
              const SizedBox(height: 8),
              RetroSwitchCard(
                switchKey: const Key('default_sticky_alarm_switch'),
                label: 'Sticky default (Alarm)',
                value: prefs.defaultStickyForAlarm,
                activeColor: accent,
                onChanged: onToggleAlarmSticky,
              ),
              const SizedBox(height: 8),
              TextField(
                key: const Key('default_nag_max_field'),
                controller: nagMaxController,
                keyboardType: TextInputType.number,
                decoration: InputDecoration(
                  labelText: 'Default Follow-Up Nag max count',
                  errorText: nagMaxError,
                ),
                onChanged: onNagMaxChanged,
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _AudioPrivacySection extends StatelessWidget {
  const _AudioPrivacySection({
    required this.prefs,
    required this.accent,
    required this.quietHoursEnabled,
    required this.onSelectChime,
    required this.onToggleVibrationOnly,
    required this.onToggleMaskLockScreen,
    required this.onOpenQuietHours,
  });

  final AppPreferences prefs;
  final Color accent;
  final bool quietHoursEnabled;
  final ValueChanged<BuiltInChime> onSelectChime;
  final ValueChanged<bool> onToggleVibrationOnly;
  final ValueChanged<bool> onToggleMaskLockScreen;
  final VoidCallback onOpenQuietHours;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SectionTitle('AUDIO, PRIVACY & QUIET HOURS', accent: accent),
        const SizedBox(height: 8),
        RetroSurfaceCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final chime in BuiltInChime.values)
                    RetroTogglePill(
                      key: Key('chime_${chime.storageKey}'),
                      label: chime.label,
                      selected: prefs.selectedChime == chime,
                      activeColor: accent,
                      onTap: () => onSelectChime(chime),
                    ),
                ],
              ),
              const SizedBox(height: 10),
              RetroSwitchCard(
                switchKey: const Key('vibration_only_switch'),
                label: 'Vibration only',
                value: prefs.vibrationOnly,
                activeColor: accent,
                onChanged: onToggleVibrationOnly,
              ),
              const SizedBox(height: 8),
              RetroSwitchCard(
                switchKey: const Key('lock_screen_mask_switch'),
                label: 'Mask lock-screen details',
                value: prefs.maskLockScreen,
                activeColor: accent,
                onChanged: onToggleMaskLockScreen,
                child: const Padding(
                  padding: EdgeInsets.only(bottom: 8),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      'Shows "1 Reminder Due" when locked',
                      style: TextStyle(
                        fontSize: 12,
                        color: TooDooColors.textMuted,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 10),
              OutlinedButton.icon(
                key: const Key('settings_quiet_hours_button'),
                onPressed: onOpenQuietHours,
                style: OutlinedButton.styleFrom(
                  side: const BorderSide(color: TooDooColors.border),
                  foregroundColor: TooDooColors.textPrimary,
                ),
                icon: const Icon(Icons.bedtime_outlined, size: 16),
                label: Text(
                  quietHoursEnabled
                      ? 'Quiet Hours (Enabled)'
                      : 'Configure Quiet Hours',
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _ByokSection extends StatelessWidget {
  const _ByokSection({
    required this.accent,
    required this.preset,
    required this.baseUrlController,
    required this.apiKeyController,
    required this.modelController,
    required this.headersController,
    required this.obscureKey,
    required this.saving,
    required this.testing,
    required this.probeResult,
    required this.onSelectPreset,
    required this.onEndpointChanged,
    required this.onToggleObscureKey,
    required this.onSave,
    required this.onClearSecrets,
    required this.onTestConnection,
  });

  final Color accent;
  final ByokPreset preset;
  final TextEditingController baseUrlController;
  final TextEditingController apiKeyController;
  final TextEditingController modelController;
  final TextEditingController headersController;
  final bool obscureKey;
  final bool saving;
  final bool testing;
  final ByokProbeResult? probeResult;
  final ValueChanged<ByokPreset> onSelectPreset;
  final VoidCallback onEndpointChanged;
  final VoidCallback onToggleObscureKey;
  final VoidCallback onSave;
  final VoidCallback onClearSecrets;
  final VoidCallback onTestConnection;

  @override
  Widget build(BuildContext context) {
    final trimmedUrl = baseUrlController.text.trim();
    final urlAssessment = trimmedUrl.isEmpty
        ? null
        : EndpointUrlPolicy.evaluate(trimmedUrl);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SectionTitle('BYOK AI PROVIDER (OPTIONAL)', accent: accent),
        const SizedBox(height: 8),
        RetroSurfaceCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                'Configure any OpenAI-compatible endpoint. Secrets live strictly in Android Keystore and are excluded from SQLite & backups.',
                style: TextStyle(fontSize: 12, color: TooDooColors.textMuted),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final item in ByokPreset.values)
                    RetroTogglePill(
                      key: Key('byok_preset_${item.storageKey}'),
                      label: item.label,
                      selected: preset == item,
                      activeColor: accent,
                      fontSize: 11,
                      onTap: () => onSelectPreset(item),
                    ),
                ],
              ),
              const SizedBox(height: 12),
              TextField(
                key: const Key('byok_base_url_field'),
                controller: baseUrlController,
                onChanged: (_) => onEndpointChanged(),
                decoration: const InputDecoration(
                  labelText: 'Base URL',
                  hintText: 'https://api.openai.com/v1',
                ),
              ),
              if (urlAssessment != null && urlAssessment.isCleartextLan) ...[
                const SizedBox(height: 6),
                Align(
                  alignment: Alignment.centerLeft,
                  child: Container(
                    key: const Key('byok_unencrypted_lan_badge'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: TooDooColors.amberAccent.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(
                        color: TooDooColors.amberAccent.withValues(alpha: 0.65),
                      ),
                    ),
                    child: Text(
                      'Unencrypted LAN',
                      style: TooDooTheme.monoNumeric.copyWith(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: TooDooColors.amberAccent,
                      ),
                    ),
                  ),
                ),
              ] else if (urlAssessment != null && !urlAssessment.allowed) ...[
                const SizedBox(height: 6),
                Text(
                  urlAssessment.reason ?? 'Invalid endpoint URL.',
                  key: const Key('byok_url_policy_error'),
                  style: const TextStyle(
                    fontSize: 11,
                    color: TooDooColors.urgencyCoral,
                  ),
                ),
              ],
              const SizedBox(height: 10),
              TextField(
                key: const Key('byok_model_field'),
                controller: modelController,
                onChanged: (_) => onEndpointChanged(),
                decoration: const InputDecoration(
                  labelText: 'Model',
                  hintText: 'gpt-4o-mini',
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const Key('byok_api_key_field'),
                controller: apiKeyController,
                obscureText: obscureKey,
                decoration: InputDecoration(
                  labelText: 'API Key (Keystore only)',
                  hintText: 'sk-...',
                  suffixIcon: IconButton(
                    tooltip: obscureKey ? 'Show key' : 'Hide key',
                    onPressed: onToggleObscureKey,
                    icon: Icon(
                      obscureKey
                          ? Icons.visibility_outlined
                          : Icons.visibility_off_outlined,
                      size: 18,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const Key('byok_custom_headers_field'),
                controller: headersController,
                maxLines: 2,
                minLines: 1,
                decoration: const InputDecoration(
                  labelText: 'Custom Headers (optional, Keystore only)',
                  hintText: 'X-Title: TooDoo',
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: FilledButton(
                      key: const Key('byok_save_button'),
                      onPressed: saving ? null : onSave,
                      style: FilledButton.styleFrom(
                        backgroundColor: accent,
                        foregroundColor: TooDooColors.canvas,
                      ),
                      child: Text(saving ? 'Saving...' : 'Save BYOK'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton(
                      key: const Key('byok_test_connection_button'),
                      onPressed: testing ? null : onTestConnection,
                      style: OutlinedButton.styleFrom(
                        side: const BorderSide(color: TooDooColors.border),
                        foregroundColor: TooDooColors.textPrimary,
                      ),
                      child: Text(testing ? 'Testing...' : 'Test Connection'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  key: const Key('byok_clear_secrets_button'),
                  onPressed: onClearSecrets,
                  child: const Text('Wipe Stored Secrets'),
                ),
              ),
              if (probeResult != null) ...[
                const SizedBox(height: 6),
                Text(
                  probeResult!.message,
                  key: const Key('byok_test_status'),
                  style: TextStyle(
                    fontSize: 12,
                    color: probeResult!.ok ? accent : TooDooColors.urgencyCoral,
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _BackupSection extends StatelessWidget {
  const _BackupSection({
    required this.accent,
    required this.exportedJson,
    required this.onExport,
    required this.onImport,
    required this.onCopy,
  });

  final Color accent;
  final String? exportedJson;
  final VoidCallback onExport;
  final VoidCallback onImport;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SectionTitle('LOCAL BACKUP (NO SECRETS)', accent: accent),
        const SizedBox(height: 8),
        RetroSurfaceCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                'Exports Reminders, Schedule Rules, Occurrences, History, '
                'Quiet Hours, and preferences as versioned JSON. '
                'BYOK credentials remain strictly in Secure Storage.',
                style: TextStyle(fontSize: 12, color: TooDooColors.textMuted),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: FilledButton(
                      key: const Key('export_json_button'),
                      onPressed: onExport,
                      style: FilledButton.styleFrom(
                        backgroundColor: accent,
                        foregroundColor: TooDooColors.canvas,
                      ),
                      child: const Text('Export JSON'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton(
                      key: const Key('import_json_button'),
                      onPressed: onImport,
                      style: OutlinedButton.styleFrom(
                        side: const BorderSide(color: TooDooColors.border),
                        foregroundColor: TooDooColors.textPrimary,
                      ),
                      child: const Text('Import JSON'),
                    ),
                  ),
                ],
              ),
              if (exportedJson != null) ...[
                const SizedBox(height: 12),
                Container(
                  decoration: BoxDecoration(
                    color: TooDooColors.surfaceElevated,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: TooDooColors.border),
                  ),
                  padding: const EdgeInsets.all(10),
                  constraints: const BoxConstraints(maxHeight: 200),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: SingleChildScrollView(
                          child: SelectableText(
                            exportedJson!,
                            key: const Key('backup_json_output'),
                            style: TooDooTheme.monoNumeric.copyWith(
                              fontSize: 11,
                              color: TooDooColors.textPrimary,
                            ),
                          ),
                        ),
                      ),
                      Align(
                        alignment: Alignment.centerRight,
                        child: TextButton.icon(
                          onPressed: onCopy,
                          icon: const Icon(Icons.copy, size: 14),
                          label: const Text('Copy'),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text, {required this.accent});

  final String text;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: TooDooTheme.monoNumeric.copyWith(
        fontSize: 11,
        fontWeight: FontWeight.w700,
        letterSpacing: 1.4,
        color: accent,
      ),
    );
  }
}

class _ImportBackupDialog extends StatefulWidget {
  const _ImportBackupDialog({required this.coordinator});

  final ReminderCoordinator coordinator;

  @override
  State<_ImportBackupDialog> createState() => _ImportBackupDialogState();
}

class _ImportBackupDialogState extends State<_ImportBackupDialog> {
  final TextEditingController _controller = TextEditingController();
  String? _errorMessage;
  bool _importing = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    setState(() {
      _importing = true;
      _errorMessage = null;
    });
    try {
      await widget.coordinator.importBackupJson(_controller.text);
      if (mounted) {
        Navigator.of(context).pop(true);
      }
    } on BackupValidationException catch (err) {
      if (mounted) {
        setState(() {
          _importing = false;
          _errorMessage = err.message;
        });
      }
    } on Object catch (err) {
      if (mounted) {
        setState(() {
          _importing = false;
          _errorMessage = 'Import failed: $err';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: TooDooColors.surface,
      scrollable: true,
      title: const Text('Import JSON Backup'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              key: const Key('import_json_field'),
              controller: _controller,
              maxLines: 6,
              decoration: const InputDecoration(
                hintText: 'Paste exported TooDoo JSON backup...',
              ),
              style: TooDooTheme.monoNumeric.copyWith(fontSize: 11),
            ),
            if (_errorMessage != null) ...[
              const SizedBox(height: 8),
              Text(
                _errorMessage!,
                key: const Key('import_error_text'),
                style: const TextStyle(
                  fontSize: 12,
                  color: TooDooColors.urgencyCoral,
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _importing ? null : () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          key: const Key('import_json_confirm_button'),
          onPressed: _importing ? null : _submit,
          child: const Text('Restore'),
        ),
      ],
    );
  }
}
