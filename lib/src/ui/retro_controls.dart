import 'package:flutter/material.dart';

import 'toodoo_theme.dart';

/// Shared low-glare hairline toggle pill used across forms and filters.
class RetroTogglePill extends StatelessWidget {
  const RetroTogglePill({
    super.key,
    required this.label,
    required this.selected,
    required this.activeColor,
    required this.onTap,
    this.padding = const EdgeInsets.symmetric(vertical: 8, horizontal: 10),
    this.fontSize = 12,
    this.fixedWidth,
  });

  final String label;
  final bool selected;
  final Color activeColor;
  final VoidCallback onTap;
  final EdgeInsetsGeometry padding;
  final double fontSize;
  final double? fixedWidth;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Container(
        width: fixedWidth,
        padding: padding,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected
              ? activeColor.withValues(alpha: 0.16)
              : TooDooColors.surfaceElevated,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: selected ? activeColor : TooDooColors.border,
          ),
        ),
        child: Text(
          label,
          style: TooDooTheme.monoNumeric.copyWith(
            fontSize: fontSize,
            fontWeight: FontWeight.w600,
            color: selected ? activeColor : TooDooColors.textMuted,
          ),
        ),
      ),
    );
  }
}

/// Shared bordered switch card container used across form sheets.
class RetroSwitchCard extends StatelessWidget {
  const RetroSwitchCard({
    super.key,
    required this.label,
    required this.value,
    required this.activeColor,
    required this.onChanged,
    this.switchKey,
    this.child,
  });

  final String label;
  final bool value;
  final Color activeColor;
  final ValueChanged<bool> onChanged;
  final Key? switchKey;
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: TooDooColors.surfaceElevated,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: TooDooColors.border),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                label,
                style: const TextStyle(color: TooDooColors.textPrimary),
              ),
              Switch(
                key: switchKey,
                value: value,
                activeThumbColor: activeColor,
                onChanged: onChanged,
              ),
            ],
          ),
          ?child,
        ],
      ),
    );
  }
}
