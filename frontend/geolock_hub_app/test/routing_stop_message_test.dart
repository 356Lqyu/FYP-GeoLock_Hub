import 'package:flutter_test/flutter_test.dart';
import 'package:geolock_hub_app/routing/routing_feedback.dart';

void main() {
  group('stopInfeasibleMessage', () {
    test('suggests removal only when the backend offers it', () {
      for (final reason in ['LEASE', 'SERVICE_WINDOW', 'SOURCE_STALE', null]) {
        expect(
          stopInfeasibleMessage(reason, canRemove: true),
          endsWith('Remove it from the route to continue.'),
        );
        expect(
          stopInfeasibleMessage(reason),
          isNot(contains('Remove it from the route')),
        );
      }
    });

    test('keeps the unstarted wording otherwise unchanged', () {
      expect(
        stopInfeasibleMessage('SOURCE_STALE', canRemove: true),
        'This donation or claim changed after planning. Remove it from the route to continue.',
      );
      expect(
        stopInfeasibleMessage('LEASE', canRemove: true),
        'This pickup can no longer finish before its claim deadline (with the 15-minute margin). Remove it from the route to continue.',
      );
    });

    test('started pickup guidance only offers completion when enabled', () {
      for (final reason in ['LEASE', 'SERVICE_WINDOW', 'SOURCE_STALE', null]) {
        final text = stopInfeasibleMessage(
          reason,
          started: true,
          canRemove: true,
        );
        expect(text, isNot(contains('Remove')));
        expect(text.toLowerCase(), isNot(contains('complete')));
        expect(
          stopInfeasibleMessage(reason, started: true, canComplete: true),
          contains('complete the pickup'),
        );
      }
      expect(
        stopInfeasibleMessage('SOURCE_STALE', started: true),
        contains('changed after planning'),
      );
    });
  });
}
