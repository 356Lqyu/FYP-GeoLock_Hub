final _zonedTimestamp = RegExp(
  r'^(\d{4})-(\d{2})-(\d{2})[Tt ](\d{2}):(\d{2})(?::(\d{2})(?:[.,]\d+)?)?(?:[Zz]|[+-](?:[01]\d|2[0-3])(?::?[0-5]\d)?)$',
);

/// Parse display timestamps without interpreting unzoned strings on the device.
DateTime? parseDisplayInstant(Object? value) {
  if (value is DateTime) return value.toUtc();
  if (value is! String) return null;
  final text = value.trim();
  final match = _zonedTimestamp.firstMatch(text);
  if (match == null) return null;
  final year = int.parse(match[1]!);
  final month = int.parse(match[2]!);
  final day = int.parse(match[3]!);
  final date = DateTime.utc(year, month, day);
  if (date.month != month ||
      date.day != day ||
      int.parse(match[4]!) > 23 ||
      int.parse(match[5]!) > 59 ||
      int.parse(match[6] ?? '0') > 59) {
    return null;
  }
  return DateTime.tryParse(text);
}

/// Malaysia uses UTC+08:00 for the contemporary timestamps shown in the app.
/// Render the shifted calendar fields directly, independent of phone settings.
String? mytTimestamp(Object? value, {DateTime? now}) {
  final instant = parseDisplayInstant(value);
  if (instant == null) return null;
  const offset = Duration(hours: 8);
  final local = instant.add(offset);
  final currentYear = (now ?? DateTime.now()).toUtc().add(offset).year;
  const weekdays = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  const months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];
  final year = local.year == currentYear ? '' : ', ${local.year}';
  final hour = (local.hour + 11) % 12 + 1;
  final minute = local.minute.toString().padLeft(2, '0');
  final period = local.hour < 12 ? 'AM' : 'PM';
  return '${weekdays[local.weekday - 1]}, ${months[local.month - 1]} '
      '${local.day}$year · $hour:$minute $period';
}
