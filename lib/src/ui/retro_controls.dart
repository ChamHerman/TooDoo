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
