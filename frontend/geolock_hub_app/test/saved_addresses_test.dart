import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolock_hub_app/location/location_result.dart';
import 'package:geolock_hub_app/location/saved_addresses.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _home = LocationResult(
  address: 'Jalan Ampang, Kuala Lumpur',
  latitude: 3.1579,
  longitude: 101.7123,
  method: LocationSelectionMethod.mapPin,
);

const _office = LocationResult(
  address: 'Persiaran Perdana, Putrajaya',
  latitude: 2.9264,
  longitude: 101.6964,
  method: LocationSelectionMethod.addressSearch,
);

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('SavedAddressStore', () {
    test('saves, renames and deletes addresses per account', () async {
      var user = 'donor-a';
      final store = SavedAddressStore(currentUserId: () => user);
      expect(await store.load(), isEmpty);

      await store.add('Home', _home);
      final saved = await store.add('  Office  ', _office);
      expect([for (final a in saved) a.label], ['Office', 'Home']);
      expect(saved.last.address, _home.address);
      expect(saved.last.latitude, _home.latitude);
      expect(saved.last.longitude, _home.longitude);

      // Saving the same point again replaces it instead of adding a copy.
      final renamedByAdd = await store.add('My flat', _home);
      expect(renamedByAdd, hasLength(2));
      expect(renamedByAdd.first.label, 'My flat');

      final renamed = await store.rename(renamedByAdd.first.id, 'Home');
      expect(renamed.first.label, 'Home');

      // Another account on the same device sees nothing.
      user = 'donor-b';
      expect(await store.load(), isEmpty);
      user = 'donor-a';

      final afterDelete = await store.remove(renamed.first.id);
      expect([for (final a in afterDelete) a.label], ['Office']);
      expect(await store.load(), hasLength(1));
    });

    test('a saved address becomes a location to check again', () async {
      final store = SavedAddressStore(currentUserId: () => 'donor-a');
      final saved = (await store.add('Home', _home)).single;
      final location = saved.toLocation();
      expect(location.method, LocationSelectionMethod.savedAddress);
      expect(location.roadAccess, isNull);
      expect(location.address, _home.address);
      expect(saved.isSamePlace(_home.latitude, _home.longitude), isTrue);
      expect(saved.isSamePlace(_office.latitude, _office.longitude), isFalse);
    });

    test('keeps at most ten addresses and refuses an empty name', () async {
      final store = SavedAddressStore(currentUserId: () => 'donor-a');
      for (var i = 0; i < SavedAddressStore.maxAddresses; i++) {
        await store.add(
          'Place $i',
          LocationResult(
            address: 'Address $i',
            latitude: 3 + i / 100,
            longitude: 101.5,
            method: LocationSelectionMethod.mapPin,
          ),
        );
      }
      await expectLater(store.add('One more', _home), throwsStateError);
      await expectLater(store.add('   ', _home), throwsStateError);
      expect(await store.load(), hasLength(SavedAddressStore.maxAddresses));
    });

    test('signed out: nothing is loaded and nothing is saved', () async {
      final store = SavedAddressStore(currentUserId: () => null);
      expect(await store.load(), isEmpty);
      await expectLater(store.add('Home', _home), throwsStateError);
    });

    test('damaged stored data is ignored', () async {
      SharedPreferences.setMockInitialValues({
        'geolock.saved_addresses.v1.donor-a': '{not json',
        'geolock.saved_addresses.v1.donor-b':
            '[{"id":"x","label":"Bad","address":"Nowhere","latitude":95,'
            '"longitude":101},{"id":"y","label":"Good","address":"KL",'
            '"latitude":3.1,"longitude":101.6}]',
      });
      expect(
        await SavedAddressStore(currentUserId: () => 'donor-a').load(),
        isEmpty,
      );
      final valid = await SavedAddressStore(
        currentUserId: () => 'donor-b',
      ).load();
      expect([for (final a in valid) a.label], ['Good']);
    });

    test('suggests the first part of the address as the name', () {
      expect(
        suggestedAddressLabel('12 Jalan Ampang, Kuala Lumpur'),
        '12 Jalan Ampang',
      );
      expect(suggestedAddressLabel(''), 'Home');
    });
  });

  testWidgets('saved addresses page lists, renames and deletes addresses', (
    tester,
  ) async {
    final store = SavedAddressStore(currentUserId: () => 'donor-a');
    await tester.runAsync(() async {
      await store.add('Home', _home);
      await store.add('Office', _office);
    });
    await tester.pumpWidget(
      MaterialApp(home: SavedAddressesPage(store: store)),
    );
    await tester.pumpAndSettle();
    expect(find.text('Home'), findsOneWidget);
    expect(find.text('Office'), findsOneWidget);
    expect(find.textContaining('kept on this device only'), findsOneWidget);
    expect(find.text('Add address'), findsOneWidget);

    await tester.tap(find.byTooltip('Rename Home'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Family home');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('Family home'), findsOneWidget);

    await tester.tap(find.byTooltip('Delete Office'));
    await tester.pumpAndSettle();
    expect(find.text('Delete saved address?'), findsOneWidget);
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(find.text('Office'), findsNothing);
    expect(find.text('Family home'), findsOneWidget);
    expect(
      [
        for (final a
            in await tester.runAsync(store.load) ?? const <SavedAddress>[])
          a.label,
      ],
      ['Family home'],
    );
  });
}
