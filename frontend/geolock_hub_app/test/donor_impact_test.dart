import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolock_hub_app/dashboard_pages.dart';

List<Map<String, dynamic>> _rows() => [
  {
    'donation_id': 'd1',
    'title': 'Rice bags',
    'donation_status': 'COLLECTED',
    'collection_path': 'DIRECT_PICKUP',
    'total_weight_kg': 12.5,
    'created_at': '2026-11-01T02:00:00Z',
  },
  {
    'donation_id': 'd2',
    'title': 'Winter clothes',
    'donation_status': 'COLLECTED',
    'collection_path': 'HUB_COLLECTION',
    'total_weight_kg': '4.25',
    'created_at': '2026-11-10T02:00:00Z',
  },
  {
    'donation_id': 'd3',
    'title': 'School books',
    'donation_status': 'AVAILABLE',
    'collection_path': 'DIRECT_PICKUP',
    'total_weight_kg': 15,
    'created_at': '2026-11-20T02:00:00Z',
  },
  {
    'donation_id': 'd4',
    'title': 'Toys',
    'donation_status': 'CANCELLED',
    'collection_path': 'HUB_COLLECTION',
    'total_weight_kg': 3,
    'created_at': '2026-11-05T02:00:00Z',
  },
  {
    'donation_id': 'd5',
    'title': 'Kitchenware',
    'donation_status': 'SUBMITTED',
    'collection_path': 'HUB_COLLECTION',
    'total_weight_kg': 6,
    'created_at': '2026-11-25T02:00:00Z',
  },
];

void main() {
  test('impact numbers come only from the donor dashboard rows', () {
    final summary = DonorImpactSummary.fromRows(_rows());
    expect(summary.submitted, 5);
    expect(summary.collected, 2);
    expect(summary.cancelled, 1);
    expect(summary.active, 2);
    expect(summary.directPickup, 2);
    expect(summary.hubCollection, 3);
    // Only COLLECTED donations count towards the weight.
    expect(summary.collectedKg, closeTo(16.75, 1e-9));
  });

  test('no donations gives zero totals', () {
    final summary = DonorImpactSummary.fromRows(const []);
    expect(summary.submitted, 0);
    expect(summary.active, 0);
    expect(summary.collectedKg, 0);
  });

  testWidgets('impact page shows collected totals and donation counts '
      'without a recent-activity list', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 1600);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DonorImpactPage(dashboardLoader: () async => _rows()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Your Impact'), findsOneWidget);
    expect(find.text('Collected donations'), findsOneWidget);
    expect(find.text('Weight collected'), findsOneWidget);
    expect(find.text('16.8 kg'), findsOneWidget);
    expect(
      find.text('Based on confirmed collected donations.'),
      findsOneWidget,
    );
    expect(find.textContaining('No environmental'), findsNothing);
    for (final label in [
      'Submitted',
      'Active',
      'Direct pickup',
      'Hub collection',
    ]) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    expect(find.text('5'), findsOneWidget);
    expect(find.text('3'), findsOneWidget);
    expect(find.text('2'), findsNWidgets(3));
    expect(find.textContaining('1 cancelled donation is'), findsOneWidget);
    // Individual donations are listed on the Donations page, not here.
    expect(find.text('Recent activity'), findsNothing);
    for (final title in [
      'Rice bags',
      'Winter clothes',
      'School books',
      'Toys',
      'Kitchenware',
    ]) {
      expect(find.text(title), findsNothing, reason: title);
    }
  });

  testWidgets('impact page without donations shows zero totals', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: DonorImpactPage(dashboardLoader: () async => [])),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('0.0 kg'), findsOneWidget);
    expect(
      find.text('Based on confirmed collected donations.'),
      findsOneWidget,
    );
    expect(find.text('Recent activity'), findsNothing);
  });
}
