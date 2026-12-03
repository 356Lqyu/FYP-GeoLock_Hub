import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import 'ngo_routing_repository.dart';

/// Contracts of the owner-scoped geometry reads.
const routeGeometryContract = 'geolock.route-geometry.v1';
const candidateGeometryContract = 'geolock.candidate-geometry.v1';

/// Colour of legs the vehicle has already driven.
const travelledLegColor = Color(0xFF9E9E9E);

enum RouteLegKind { travelled, remaining, planned, returnToDepot, unknown }

RouteLegKind _kind(Object? value) => switch (value) {
  'TRAVELLED' => RouteLegKind.travelled,
  'REMAINING' => RouteLegKind.remaining,
  'PLANNED' => RouteLegKind.planned,
  'RETURN' => RouteLegKind.returnToDepot,
  _ => RouteLegKind.unknown,
};

/// One leg as the database verified it. Only a VERIFIED leg carries points;
/// HIDDEN (privacy) and UNAVAILABLE (no stored path, or the road network
/// changed) legs are never drawn, and nothing is ever drawn in their place.
class RouteLeg {
  const RouteLeg({
    required this.seq,
    required this.kind,
    required this.status,
    required this.points,
    this.fromTask,
    this.toTask,
  });
  final int seq;
  final RouteLegKind kind;
  final String status;
  final String? fromTask, toTask;
  final List<LatLng> points;

  bool get drawable =>
      status == 'VERIFIED' &&
      points.length >= 2 &&
      kind != RouteLegKind.unknown;

  static RouteLeg fromRow(Map<String, dynamic> row) {
    final seq = row['seq'];
    final status = row['status'];
    final points = <LatLng>[];
    final raw = row['points'];
    var valid = status == 'VERIFIED' && raw is List;
    if (valid) {
      for (final p in raw) {
        if (p is! List ||
            p.length != 2 ||
            p[0] is! num ||
            p[1] is! num ||
            !(p[0] as num).isFinite ||
            !(p[1] as num).isFinite ||
            (p[0] as num).abs() > 90 ||
            (p[1] as num).abs() > 180) {
          valid = false;
          break;
        }
        points.add(LatLng((p[0] as num).toDouble(), (p[1] as num).toDouble()));
      }
    }
    return RouteLeg(
      seq: seq is int ? seq : -1,
      kind: _kind(row['kind']),
      // A malformed VERIFIED leg is treated as unavailable: no points at all.
      status: status == 'VERIFIED' && !valid
          ? 'UNAVAILABLE'
          : (status is String ? status : 'UNAVAILABLE'),
      points: valid ? List.unmodifiable(points) : const [],
      fromTask: row['from_task_id'] is String ? row['from_task_id'] : null,
      toTask: row['to_task_id'] is String ? row['to_task_id'] : null,
    );
  }
}

class RouteGeometry {
  const RouteGeometry(this.legs);
  final List<RouteLeg> legs;

  static RouteGeometry fromLegs(Object? value) => RouteGeometry(
    List.unmodifiable(
      [for (final row in routingRows(value ?? const [])) RouteLeg.fromRow(row)]
        ..sort((a, b) => a.seq.compareTo(b.seq)),
    ),
  );

  bool get anyDrawn => legs.any((leg) => leg.drawable);
  bool get allDrawn =>
      legs.isNotEmpty &&
      legs.every((leg) => leg.drawable || leg.status == 'SAME_LOCATION');
  bool get anyHidden => legs.any((leg) => leg.status == 'HIDDEN');

  /// Task order of the outbound (non-return) legs.
  List<String?> get stopOrder => [
    for (final leg in legs)
      if (leg.kind == RouteLegKind.planned ||
          leg.kind == RouteLegKind.remaining)
        leg.toTask,
  ];

  /// Points of every drawn leg, for the camera bounds.
  Iterable<LatLng> get drawnPoints =>
      legs.where((leg) => leg.drawable).expand((leg) => leg.points);

  /// The same legs, with every leg that starts or ends at a pickup outside
  /// [shownTasks] turned HIDDEN (no points). The depot (null task) is always
  /// shown. Used so no road line ever leads to a pickup without a marker.
  RouteGeometry limitedTo(Set<Object?> shownTasks) => RouteGeometry(
    List.unmodifiable([
      for (final leg in legs)
        (leg.fromTask == null || shownTasks.contains(leg.fromTask)) &&
                (leg.toTask == null || shownTasks.contains(leg.toTask))
            ? leg
            : RouteLeg(
                seq: leg.seq,
                kind: leg.kind,
                status: 'HIDDEN',
                points: const [],
                fromTask: leg.fromTask,
                toTask: leg.toTask,
              ),
    ]),
  );
}

/// Where each pickup's verified road path meets the road (its road node),
/// keyed by task ID: the last point of a drawn leg into the stop, otherwise
/// the first point of a drawn leg out of it. Only drawable (VERIFIED, with
/// points) legs count, so a HIDDEN or UNAVAILABLE leg never yields a point:
/// nothing is invented. Call it on geometry already limited to the shown
/// pickups (see [RouteGeometry.limitedTo]).
Map<String, LatLng> roadAccessPoints(RouteGeometry? geometry) {
  final result = <String, LatLng>{};
  for (final leg in geometry?.legs ?? const <RouteLeg>[]) {
    if (!leg.drawable) continue;
    final to = leg.toTask, from = leg.fromTask;
    if (to != null) result.putIfAbsent(to, () => leg.points.last);
    if (from != null) result.putIfAbsent(from, () => leg.points.first);
  }
  return result;
}

/// Great-circle distance in metres (display decisions only, never routing).
double metresBetween(LatLng a, LatLng b) {
  const earth = 6371008.8;
  double rad(double degrees) => degrees * math.pi / 180;
  final dLat = rad(b.latitude - a.latitude);
  final dLon = rad(b.longitude - a.longitude);
  final h =
      math.pow(math.sin(dLat / 2), 2) +
      math.cos(rad(a.latitude)) *
          math.cos(rad(b.latitude)) *
          math.pow(math.sin(dLon / 2), 2);
  return 2 * earth * math.asin(math.min(1, math.sqrt(h)));
}

/// Two map points closer than this are drawn as one marker.
const sameMapSpotMetres = 3.0;

/// One road-access marker: a road point and the stop numbers that use it.
class RoadAccessSpot {
  RoadAccessSpot(this.position, int stop) : stops = [stop];
  final LatLng position;
  final List<int> stops;

  String get title => 'Road access for ${stopNumbersLabel(stops)}';
}

/// "stop 2", "stops 2 and 3", "stops 1, 2 and 3".
String stopNumbersLabel(List<int> stops) {
  if (stops.length == 1) return 'stop ${stops.single}';
  final head = stops.sublist(0, stops.length - 1).join(', ');
  return 'stops $head and ${stops.last}';
}

/// Road-access markers for the shown pickups, in stop order.
///
/// [stops] are (stop number, task ID, pickup location); a stop without a
/// shown pickup location gets no road-access marker. A road point is left out
/// when it is on top of a pickup pin or the depot (that pin already marks the
/// spot), and stops sharing one road node share one marker.
List<RoadAccessSpot> roadAccessSpots({
  required List<(int, Object?, LatLng?)> stops,
  required Map<String, LatLng> access,
  LatLng? depot,
}) {
  final pins = [?depot, for (final (_, _, pickup) in stops) ?pickup];
  final spots = <RoadAccessSpot>[];
  for (final (number, task, pickup) in stops) {
    final point = access[task];
    if (pickup == null || point == null) continue;
    if (pins.any((pin) => metresBetween(pin, point) <= sameMapSpotMetres)) {
      continue;
    }
    final shared = spots.where(
      (spot) => metresBetween(spot.position, point) <= sameMapSpotMetres,
    );
    if (shared.isNotEmpty) {
      shared.first.stops.add(number);
    } else {
      spots.add(RoadAccessSpot(point, number));
    }
  }
  return spots;
}

/// Road polylines of the verified legs: remaining/planned legs solid in
/// [primary], the return to the depot dashed in [primary], travelled legs grey.
Set<Polyline> routePolylines(
  RouteGeometry? geometry, {
  required Color primary,
}) => {
  for (final leg in geometry?.legs ?? const <RouteLeg>[])
    if (leg.drawable)
      Polyline(
        polylineId: PolylineId('leg-${leg.seq}'),
        points: leg.points,
        color: leg.kind == RouteLegKind.travelled ? travelledLegColor : primary,
        width: leg.kind == RouteLegKind.travelled ? 4 : 5,
        zIndex: switch (leg.kind) {
          RouteLegKind.travelled => 0,
          RouteLegKind.returnToDepot => 1,
          _ => 2,
        },
        patterns: leg.kind == RouteLegKind.returnToDepot
            ? [PatternItem.dash(18), PatternItem.gap(12)]
            : const <PatternItem>[],
        jointType: JointType.round,
      ),
};

/// Bounds covering every marker and every drawn road point; null when they
/// are a single point.
LatLngBounds? routeBounds(Iterable<LatLng> points) {
  final list = points.toList();
  if (list.length < 2) return null;
  final lats = list.map((p) => p.latitude).toList()..sort();
  final lons = list.map((p) => p.longitude).toList()..sort();
  if (lats.first == lats.last && lons.first == lons.last) return null;
  return LatLngBounds(
    southwest: LatLng(lats.first, lons.first),
    northeast: LatLng(lats.last, lons.last),
  );
}

/// What the map can show for its road path.
enum RouteGeometryState {
  loading,
  verified,
  partiallyHidden,
  hidden,
  partiallyUnavailable,
  unavailable,
  readFailed,
}

/// The state of a read: [loading] while it is in flight, [failed] when it
/// threw (a network or server error, never "no path").
RouteGeometryState routeGeometryState(
  RouteGeometry? geometry, {
  required bool loading,
  required bool failed,
}) {
  if (loading) return RouteGeometryState.loading;
  if (failed) return RouteGeometryState.readFailed;
  if (geometry == null || geometry.legs.isEmpty) {
    return RouteGeometryState.unavailable;
  }
  if (geometry.allDrawn) return RouteGeometryState.verified;
  if (!geometry.anyDrawn) {
    return geometry.anyHidden
        ? RouteGeometryState.hidden
        : RouteGeometryState.unavailable;
  }
  return geometry.anyHidden
      ? RouteGeometryState.partiallyHidden
      : RouteGeometryState.partiallyUnavailable;
}

/// One concise line under the map; null when the whole path is drawn.
String? routeGeometryMessage(RouteGeometryState state) => switch (state) {
  RouteGeometryState.loading => 'Loading road path...',
  RouteGeometryState.verified => null,
  RouteGeometryState.partiallyHidden => 'Part of the road path is hidden.',
  RouteGeometryState.hidden => 'Road path is hidden.',
  RouteGeometryState.partiallyUnavailable =>
    'Part of the road path is unavailable.',
  RouteGeometryState.unavailable => 'Road path unavailable.',
  RouteGeometryState.readFailed => 'Unable to load road path.',
};
