import 'package:flutter_test/flutter_test.dart';
import 'package:geolock_hub_app/ui/myt_timestamp.dart';

void main() {
  final now = DateTime.utc(2026, 11, 30);
  test('uses Malaysia time with a weekday, AM/PM and minute padding', () {
    expect(
      mytTimestamp('2026-11-30T13:43:00Z', now: now),
      'Mon, Nov 30 · 9:43 PM',
    );
    expect(
      mytTimestamp('2026-11-30T04:05:00+00:00', now: now),
      'Mon, Nov 30 · 12:05 PM',
    );
    expect(
      mytTimestamp('2026-11-30T18:05:00+02:00', now: now),
      'Tue, Dec 1 · 12:05 AM',
    );
  });

  test('uses the MYT year and includes a year for cross-year timestamps', () {
    const instant = '2026-12-31T18:15:00Z';
    expect(mytTimestamp(instant, now: now), 'Fri, Jan 1, 2027 · 2:15 AM');
    expect(
      mytTimestamp(instant, now: DateTime.utc(2026, 12, 31, 17)),
      'Fri, Jan 1 · 2:15 AM',
    );
    expect(
      mytTimestamp(DateTime.utc(2025, 12, 30, 2), now: now),
      'Tue, Dec 30, 2025 · 10:00 AM',
    );
  });

  test('missing, malformed and timezone-less values have no display value', () {
    for (final value in [
      null,
      'invalid',
      '2026-11-30',
      '2026-11-30T13:43:00',
      '2026-02-30T13:43:00Z',
      '2026-11-30T24:03:00Z',
      '2026-11-30T13:43:00+26:00',
    ]) {
      expect(mytTimestamp(value, now: now), isNull);
    }
  });
}
