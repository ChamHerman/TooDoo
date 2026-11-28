/// Formats [value] as `YYYY-MM-DD HH:MM` for tabular monospace display.
String formatDateTimeStamp(DateTime value) {
  String pad2(int n) => n.toString().padLeft(2, '0');
  return '${value.year}-${pad2(value.month)}-${pad2(value.day)} '
      '${pad2(value.hour)}:${pad2(value.minute)}';
}

/// Formats a compact human-readable relative delta between [from] and [target].
String formatRelativeCountdown(DateTime from, DateTime target) {
  final diff = target.difference(from);
  if (diff.isNegative) {
    final overdue = from.difference(target);
    return 'due ${_compactDuration(overdue)} ago';
  }
  if (diff.inSeconds < 60) {
    return 'in <1m';
  }
  return 'in ${_compactDuration(diff)}';
}

String _compactDuration(Duration duration) {
  final days = duration.inDays;
  final hours = duration.inHours.remainder(24);
  final minutes = duration.inMinutes.remainder(60);
  if (days > 0) {
    return hours > 0 ? '${days}d ${hours}h' : '${days}d';
  }
  if (hours > 0) {
    return minutes > 0 ? '${hours}h ${minutes}m' : '${hours}h';
  }
  return '${minutes}m';
}
