import 'package:flutter/material.dart';

import '../domain/platform_contracts.dart';
import 'retro_controls.dart';
import 'toodoo_theme.dart';

/// Quiet top banner highlighting missing OS permission/power readiness gates.
class HealthCheckBanner extends StatelessWidget {
  const HealthCheckBanner({
    super.key,
    required this.status,
    required this.onOpenIssue,
  });

  final HealthCheckStatus status;
  final ValueChanged<HealthCheckIssue> onOpenIssue;

  static const Map<HealthCheckIssue, ({String message, String actionLabel})>
  _issueMeta = {
    HealthCheckIssue.notificationsDenied: (
      message: 'Notifications are disabled',
      actionLabel: 'Enable',
    ),
    HealthCheckIssue.exactAlarmsDenied: (
      message: 'Exact alarms are not permitted',
      actionLabel: 'Allow',
    ),
    HealthCheckIssue.batteryOptimizationEnabled: (
      message: 'Battery optimization may delay alerts',
      actionLabel: 'Exempt',
    ),
  };

  @override
  Widget build(BuildContext context) {
    if (status.isHealthy) {
      return const SizedBox.shrink();
    }
    final accent = Theme.of(context).colorScheme.primary;
    return RetroSurfaceCard(
      key: const Key('health_check_banner'),
      borderColor: TooDooColors.urgencyCoral.withValues(alpha: 0.65),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Icon(
                Icons.health_and_safety_outlined,
                size: 15,
                color: TooDooColors.urgencyCoral,
              ),
              const SizedBox(width: 6),
              Text(
                'HEALTH CHECK',
                style: TooDooTheme.monoNumeric.copyWith(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 1.2,
                  color: TooDooColors.urgencyCoral,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          for (final issue in status.issues)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      _issueMeta[issue]!.message,
                      style: const TextStyle(
                        fontSize: 12,
                        color: TooDooColors.textPrimary,
                      ),
                    ),
                  ),
                  TextButton(
                    key: Key('health_action_${issue.name}'),
                    onPressed: () => onOpenIssue(issue),
                    style: TextButton.styleFrom(
                      foregroundColor: accent,
                      minimumSize: const Size(48, 44),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                    ),
                    child: Text(_issueMeta[issue]!.actionLabel),
                  ),
                ],
              ),
            ),
          if (!status.batteryOptimizationExempt &&
              status.oemGuidance.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                status.oemGuidance,
                key: const Key('health_check_oem_guidance'),
                style: const TextStyle(
                  fontSize: 11,
                  color: TooDooColors.textMuted,
                ),
              ),
            ),
        ],
      ),
    );
  }
}
