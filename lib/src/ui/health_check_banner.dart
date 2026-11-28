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
    HealthCheckIssue.batteryOptimizationActive: (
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
          const SizedBox(height: 8),
          for (final issue in status.issues)
            Padding(
              padding: const EdgeInsets.only(top: 4),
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
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: Text(_issueMeta[issue]!.actionLabel),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
