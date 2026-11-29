import 'package:flutter_test/flutter_test.dart';
import 'package:geolock_hub_app/location/road_routing.dart';
import 'package:geolock_hub_app/location/service_area.dart';

void main() {
  group('ServiceArea.isClearlyOutside', () {
    test('places in Kuala Lumpur, Selangor and Putrajaya are inside', () {
      for (final (name, lat, lon) in const [
        ('Kuala Lumpur', 3.1390, 101.6869),
        ('Shah Alam', 3.0733, 101.5185),
        ('Putrajaya', 2.9264, 101.6964),
        ('Klang', 3.0449, 101.4456),
        ('Sekinchan', 3.5050, 101.1040),
      ]) {
        expect(ServiceArea.isClearlyOutside(lat, lon), isFalse, reason: name);
      }
    });

    test('places outside the approved road network are outside', () {
      for (final (name, lat, lon) in const [
        ('Melaka', 2.1896, 102.2501),
        ('Seremban', 2.7256, 101.9424),
        ('Nilai', 2.8150, 101.7980),
        ('Port Dickson', 2.5228, 101.7960),
        ('Bentong', 3.5226, 101.9087),
        ('Ipoh', 4.5975, 101.0901),
        ('Johor Bahru', 1.4927, 103.7414),
      ]) {
        expect(ServiceArea.isClearlyOutside(lat, lon), isTrue, reason: name);
      }
    });
  });

  group('unroutable location wording', () {
    const unroutable = RoadAccessResult(
      routable: false,
      reasonCode: 'NO_DRIVABLE_NODE_WITHIN_500M',
    );

    test('outside the service area names the supported area', () {
      final melaka = unroutable.forPoint(2.1896, 102.2501);
      expect(melaka.routable, isFalse);
      expect(melaka.outsideServiceArea, isTrue);
      expect(melaka.reasonCode, 'NO_DRIVABLE_NODE_WITHIN_500M');
      expect(
        melaka.summary,
        'This location is outside the current service area. GeoLock Hub '
        'currently supports Kuala Lumpur, Selangor and Putrajaya only.',
      );
    });

    test('inside the service area asks to move closer to a road', () {
      final kualaLumpur = unroutable.forPoint(3.1390, 101.6869);
      expect(kualaLumpur.outsideServiceArea, isFalse);
      expect(
        kualaLumpur.summary,
        'No reachable road found nearby. Move the pin closer to a road '
        'vehicles can access.',
      );
    });

    test('a routable result is never relabelled', () {
      const routable = RoadAccessResult(routable: true, snapDistanceM: 12);
      final result = routable.forPoint(2.1896, 102.2501);
      expect(result.routable, isTrue);
      expect(result.outsideServiceArea, isFalse);
      expect(result.summary, '12 m from a drivable road');
    });

    test('a future OUTSIDE_SERVICE_AREA server code is understood', () {
      final result = RoadAccessResult.fromJson(const {
        'routable': false,
        'max_snap_distance_m': 500,
        'reason_code': 'OUTSIDE_SERVICE_AREA',
      });
      expect(result.outsideServiceArea, isTrue);
      expect(result.summary, outsideServiceAreaMessage);
    });

    test('the current server code keeps the 500 m limit from the server', () {
      final result = RoadAccessResult.fromJson(const {
        'routable': false,
        'snap_distance_m': null,
        'max_snap_distance_m': 500,
        'reason_code': 'NO_DRIVABLE_NODE_WITHIN_500M',
      });
      expect(result.routable, isFalse);
      expect(result.maxSnapDistanceM, 500);
      expect(result.outsideServiceArea, isFalse);
      expect(result.summary, noNearbyRoadMessage);
    });
  });
}
