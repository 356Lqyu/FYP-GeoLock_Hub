import 'dart:ui' as ui;
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import '../claim_card.dart';
import '../ui/donation_card_content.dart';
import '../ui/geolock_role_style.dart';
import 'ngo_routing_repository.dart';
import 'pickup_identity.dart';
import 'route_geometry.dart';
import 'route_display_formatters.dart';
import 'stop_timing_labels.dart';

typedef RoutingMapBuilder = Widget Function(Set<Marker> markers);

LatLng? routingPoint(Map<String, dynamic> value) {
  final lat = value['latitude'], lon = value['longitude'];
  if (lat is! num ||
      lon is! num ||
      !lat.isFinite ||
      !lon.isFinite ||
      lat.abs() > 90 ||
      lon.abs() > 180) {
    return null;
  }
  return LatLng(lat.toDouble(), lon.toDouble());
}

/// Shown pickup stops that sit at exactly the same coordinates, drawn as one
/// pin. Grouping is by exact coordinate equality only (no tolerance): distinct
/// nearby donors always keep their own pins. A stop without shown coordinates
/// (location withheld) is never part of any group, label, count or list.
class PickupPinGroup {
  PickupPinGroup(this.position);
  final LatLng position;

  /// Stop numbers in route order (1-based, the same numbers as the stop list).
  final List<int> numbers = [];

  /// The stops' existing display data, in route order.
  final List<Map<String, dynamic>> stops = [];

  bool get shared => numbers.length > 1;

  String get markerId => 'pickup-${numbers.join('-')}';

  /// "2", "2, 3", "2, 3, 4", then "2, 3 +3" for larger groups.
  String get label => numbers.length <= 3
      ? numbers.join(', ')
      : '${numbers[0]}, ${numbers[1]} +${numbers.length - 2}';
}

/// Shown stops grouped by identical coordinates, in route order. The route's
/// stops, order and coordinates are only read, never changed.
List<PickupPinGroup> pickupPinGroups(Map<String, dynamic> route) {
  final groups = <PickupPinGroup>[];
  for (final (i, stop) in routingRows(route['stops'] ?? []).indexed) {
    final point = routingPoint(stop);
    if (point == null) continue;
    final group = groups.firstWhere(
      (g) => g.position == point,
      orElse: () {
        final created = PickupPinGroup(point);
        groups.add(created);
        return created;
      },
    );
    group.numbers.add(i + 1);
    group.stops.add(stop);
  }
  return groups;
}

Set<Marker> proposedMarkers(
  Map<String, dynamic> route,
  Map<int, BitmapDescriptor> icons, {
  Map<String, BitmapDescriptor> groupIcons = const {},
  void Function(PickupPinGroup group)? onSharedPinTap,
}) {
  final result = <Marker>{};
  final depot = routingPoint(routingObject(route['depot'] ?? {}));
  if (depot != null) {
    result.add(
      Marker(
        markerId: const MarkerId('depot'),
        position: depot,
        icon:
            icons[0] ??
            BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueBlue),
        anchor: icons[0] == null
            ? const Offset(0.5, 1)
            : const Offset(0.5, 0.5),
        infoWindow: const InfoWindow(title: 'NGO depot — start and return'),
      ),
    );
  }
  for (final group in pickupPinGroups(route)) {
    if (!group.shared) {
      final number = group.numbers.single;
      final stop = group.stops.single;
      result.add(
        Marker(
          markerId: MarkerId(group.markerId),
          position: group.position,
          icon: icons[number] ?? BitmapDescriptor.defaultMarker,
          infoWindow: InfoWindow(
            title: '$number. ${stop['display_name'] ?? stop['task_id']}',
            snippet: routeDisplayAddress(stop['display_address']),
          ),
        ),
      );
      continue;
    }
    // One pin for several stops at the same coordinates (never moved).
    final icon = groupIcons[group.label];
    result.add(
      Marker(
        markerId: MarkerId(group.markerId),
        position: group.position,
        icon: icon ?? BitmapDescriptor.defaultMarker,
        anchor: icon == null ? const Offset(0.5, 1) : const Offset(0.5, 0.5),
        infoWindow: InfoWindow(
          title:
              '${stopNumbersLabel(group.numbers).replaceFirst('s', 'S')} · same location',
          snippet: 'Tap the pin to see each stop.',
        ),
        onTap: onSharedPinTap == null ? null : () => onSharedPinTap(group),
      ),
    );
  }
  return result;
}

/// Read-only list of the stops at one shared location, one row per stop.
/// It offers no collection or completion action: each pickup is still done
/// separately from its own stop in the stop list.
class SharedPickupStopsSheet extends StatelessWidget {
  const SharedPickupStopsSheet({super.key, required this.group});
  final PickupPinGroup group;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SafeArea(
      child: Padding(
        key: const Key('shared-pickup-sheet'),
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '${group.numbers.length} stops at this location',
              style: theme.textTheme.titleMedium,
            ),
            const SizedBox(height: 4),
            Text(
              'Each pickup is collected and completed separately from its own stop.',
              style: theme.textTheme.bodySmall,
            ),
            // Only for an unbroken run of stops; separate visits to the same
            // place are not described as one continuous visit.
            if (consecutiveStopNumbers(group.numbers))
              Text(
                sameLocationSequenceText,
                key: const Key('shared-pickup-sequence'),
                style: theme.textTheme.bodySmall,
              ),
            const SizedBox(height: 8),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final (i, stop) in group.stops.indexed)
                    _SharedStopRow(number: group.numbers[i], stop: stop),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SharedStopRow extends StatelessWidget {
  const _SharedStopRow({required this.number, required this.stop});
  final int number;
  final Map<String, dynamic> stop;

  @override
  Widget build(BuildContext context) {
    final address = routeDisplayAddress(stop['display_address']);
    final reference =
        stop['pickup_reference'] as String? ?? pickupReference(stop);
    final referenceLabel =
        stop['pickup_reference_label'] as String? ??
        pickupReferenceLabel(stop['source_type']);
    return ListTile(
      key: Key('shared-pickup-stop-$number'),
      contentPadding: EdgeInsets.zero,
      leading: CircleAvatar(
        radius: 14,
        backgroundColor: pickupMarkerColor,
        child: Text(
          '$number',
          style: const TextStyle(color: Colors.white, fontSize: 13),
        ),
      ),
      title: Text('Stop $number · ${stop['display_name'] ?? 'Pickup'}'),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (address.isNotEmpty) Text(address),
          if (reference != null) Text('$referenceLabel $reference'),
        ],
      ),
    );
  }
}

/// Colours of the map legend (the pickup colour matches the numbered pins).
const pickupMarkerColor = Colors.deepOrange;
const roadAccessMarkerColor = Color(0xFF00897B);

/// Icon slot used for the road-access marker in the icon cache.
const _roadAccessIcon = -1;

/// Road-access markers: where each shown pickup's verified driving route meets
/// the road. Derived only from drawable legs of [geometry] (already limited to
/// the shown pickups), so a hidden or unavailable leg never produces one.
/// No line is ever drawn between a road-access marker and its pickup pin.
Set<Marker> roadAccessMarkers(
  Map<String, dynamic> route,
  RouteGeometry? geometry,
  Map<int, BitmapDescriptor> icons,
) {
  final spots = roadAccessSpots(
    stops: [
      for (final (i, stop) in routingRows(route['stops'] ?? []).indexed)
        (i + 1, stop['task_id'], routingPoint(stop)),
    ],
    access: roadAccessPoints(geometry),
    depot: routingPoint(routingObject(route['depot'] ?? {})),
  );
  return {
    for (final spot in spots)
      Marker(
        markerId: MarkerId('road-access-${spot.stops.first}'),
        position: spot.position,
        icon:
            icons[_roadAccessIcon] ??
            BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueCyan),
        anchor: icons[_roadAccessIcon] == null
            ? const Offset(0.5, 1)
            : const Offset(0.5, 0.5),
        infoWindow: InfoWindow(
          title: spot.title,
          snippet:
              'The driving route reaches the road here. The numbered pin shows the pickup location.',
        ),
      ),
  };
}

/// Small key under the route map. Road access and Driving route appear only
/// when the map actually shows them.
class RouteMapLegend extends StatelessWidget {
  const RouteMapLegend({
    super.key,
    required this.showRoadAccess,
    required this.showRoute,
    this.showSharedLocation = false,
  });
  final bool showRoadAccess, showRoute, showSharedLocation;

  @override
  Widget build(BuildContext context) {
    final style = Theme.of(context).textTheme.bodySmall;
    Widget item(Key key, Widget swatch, String label) => Row(
      key: key,
      mainAxisSize: MainAxisSize.min,
      children: [
        swatch,
        const SizedBox(width: 6),
        Text(label, style: style),
      ],
    );
    Widget dot(Color color, {bool ring = false}) => Container(
      width: 12,
      height: 12,
      decoration: BoxDecoration(
        color: ring ? Colors.white : color,
        shape: BoxShape.circle,
        border: ring ? Border.all(color: color, width: 3) : null,
      ),
    );
    return Padding(
      key: const Key('route-map-legend'),
      padding: const EdgeInsets.only(top: 6),
      child: Wrap(
        spacing: 14,
        runSpacing: 4,
        children: [
          item(
            const Key('legend-pickup'),
            dot(pickupMarkerColor),
            'Pickup location',
          ),
          if (showRoadAccess)
            item(
              const Key('legend-road-access'),
              dot(roadAccessMarkerColor, ring: true),
              'Road access',
            ),
          if (showSharedLocation)
            item(
              const Key('legend-shared-pickup'),
              dot(pickupMarkerColor),
              'Same location (e.g. 2, 3)',
            ),
          if (showRoute)
            item(
              const Key('legend-route'),
              Container(
                width: 18,
                height: 4,
                color: Theme.of(context).colorScheme.primary,
              ),
              'Driving route',
            ),
        ],
      ),
    );
  }
}

/// Test seam that also receives the road polylines.
typedef RoutingGeometryMapBuilder =
    Widget Function(Set<Marker> markers, Set<Polyline> polylines);

/// The map claims every gesture that starts inside it (one-finger pan, pinch
/// zoom, rotate), so the surrounding Route Details list cannot steal the drag.
/// Gestures that start outside the map still scroll the page.
const Set<Factory<OneSequenceGestureRecognizer>> routeMapGestureRecognizers = {
  Factory<OneSequenceGestureRecognizer>(EagerGestureRecognizer.new),
};

/// Fits the camera to the route at most once per map, and never after the user
/// has touched the map.
class RouteCameraFit {
  bool _userMoved = false;
  bool _fittedGeometry = false;
  bool get userMoved => _userMoved;
  void userInteracted() => _userMoved = true;

  /// Whether to fit now. [withGeometry] is true once road points are known:
  /// the first such fit is allowed (it widens the marker-only view), later
  /// re-reads never move the camera again.
  bool shouldFit({required bool withGeometry}) {
    if (_userMoved) return false;
    if (!withGeometry) return !_fittedGeometry;
    if (_fittedGeometry) return false;
    _fittedGeometry = true;
    return true;
  }
}

/// The production map. Kept separate so its gesture configuration is testable.
GoogleMap buildRouteGoogleMap({
  required Set<Marker> markers,
  required Set<Polyline> polylines,
  required void Function(GoogleMapController) onMapCreated,
}) => GoogleMap(
  initialCameraPosition: CameraPosition(
    target: markers.first.position,
    zoom: 13,
  ),
  markers: markers,
  polylines: polylines,
  gestureRecognizers: routeMapGestureRecognizers,
  scrollGesturesEnabled: true,
  zoomGesturesEnabled: true,
  rotateGesturesEnabled: true,
  tiltGesturesEnabled: false,
  zoomControlsEnabled: true,
  myLocationEnabled: false,
  myLocationButtonEnabled: false,
  mapToolbarEnabled: false,
  onMapCreated: onMapCreated,
);

/// Depot and numbered pickup markers, plus the road path the database
/// verified (see [routePolylines]). Legs without verified geometry are left
/// out: no Directions request, straight line or substituted cost is ever drawn.
class ProposedRouteMap extends StatefulWidget {
  const ProposedRouteMap({
    super.key,
    required this.route,
    this.mapBuilder,
    this.geometryLoader,
    this.geometryKey,
    this.geometryMapBuilder,
  });
  final Map<String, dynamic> route;

  /// Markers-only test seam (no geometry is fetched with it).
  final RoutingMapBuilder? mapBuilder;

  /// Owner-scoped geometry read. Null: markers only.
  final Future<RouteGeometry?> Function()? geometryLoader;

  /// Identity of the read: route or candidate, signed-in account and the
  /// page's server-read generation. Geometry is re-read (and the old path
  /// cleared) only when this changes; ordinary rebuilds keep it.
  final Object? geometryKey;
  final RoutingGeometryMapBuilder? geometryMapBuilder;
  @override
  State<ProposedRouteMap> createState() => _ProposedRouteMapState();
}

class _ProposedRouteMapState extends State<ProposedRouteMap> {
  final Map<int, BitmapDescriptor> _icons = {};
  final Map<String, BitmapDescriptor> _groupIcons = {};
  final RouteCameraFit _camera = RouteCameraFit();
  RouteGeometry? _geometry;
  bool _loading = false;
  bool _failed = false;
  int _generation = 0;
  GoogleMapController? _controller;

  bool get _fetches =>
      widget.geometryLoader != null &&
      (widget.mapBuilder == null || widget.geometryMapBuilder != null);

  @override
  void initState() {
    super.initState();
    if (widget.mapBuilder == null &&
        widget.geometryMapBuilder == null &&
        proposedMarkers(widget.route, {}).isNotEmpty) {
      _drawIcons();
    }
    _load();
  }

  @override
  void didUpdateWidget(covariant ProposedRouteMap oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.geometryKey != widget.geometryKey ||
        (oldWidget.geometryLoader == null) != (widget.geometryLoader == null)) {
      _load();
    }
  }

  @override
  void dispose() {
    _generation++;
    super.dispose();
  }

  /// Clears the previous path first (authorization is re-checked by every
  /// read), then shows only the newest response.
  Future<void> _load() async {
    final generation = ++_generation;
    _geometry = null;
    _failed = false;
    _loading = _fetches;
    if (!_fetches) return;
    RouteGeometry? result;
    var failed = false;
    try {
      result = await widget.geometryLoader!();
    } catch (_) {
      failed = true; // A failed read is not "no path": offer Retry.
    }
    if (!mounted || generation != _generation) return;
    setState(() {
      _geometry = result;
      _failed = failed;
      _loading = false;
    });
    _fit();
  }

  void _retry() => setState(() {
    _load();
  });

  /// Legs are drawn only between points that are shown as markers: a pickup
  /// whose marker is hidden (for example its lease is about to expire) never
  /// has a road line leading to it.
  RouteGeometry? get _visibleGeometry {
    final geometry = _geometry;
    if (geometry == null) return null;
    final shown = {
      for (final stop in routingRows(widget.route['stops'] ?? []))
        if (routingPoint(stop) != null) stop['task_id'],
    };
    return geometry.limitedTo(shown);
  }

  void _fit() {
    final controller = _controller;
    final points = _visibleGeometry?.drawnPoints.toList() ?? const <LatLng>[];
    if (controller == null ||
        !_camera.shouldFit(withGeometry: points.isNotEmpty)) {
      return;
    }
    final bounds = routeBounds([
      for (final marker in proposedMarkers(widget.route, const {}))
        marker.position,
      ...points,
    ]);
    if (bounds != null) {
      controller.animateCamera(CameraUpdate.newLatLngBounds(bounds, 48));
    }
  }

  Future<BitmapDescriptor?> _icon(
    void Function(Canvas canvas) paint, {
    double size = 40,
    int pixelWidth = 64,
  }) async {
    final recorder = ui.PictureRecorder();
    paint(Canvas(recorder));
    final picture = recorder.endRecording();
    final image = await picture.toImage(pixelWidth, 64);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    picture.dispose();
    return bytes == null
        ? null
        : BitmapDescriptor.bytes(
            bytes.buffer.asUint8List(),
            width: size * pixelWidth / 64,
            height: size,
          );
  }

  void _label(Canvas canvas, String text, TextStyle style) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: TextDirection.ltr,
    )..layout();
    painter.paint(
      canvas,
      Offset(32 - painter.width / 2, 32 - painter.height / 2),
    );
  }

  Future<void> _drawIcons() async {
    // Depot: a square house badge, unlike the round numbered pickups.
    final depot = await _icon((canvas) {
      final outer = RRect.fromRectAndRadius(
        const Rect.fromLTWH(3, 3, 58, 58),
        const Radius.circular(12),
      );
      canvas.drawRRect(outer, Paint()..color = Colors.white);
      canvas.drawRRect(
        outer.deflate(4),
        Paint()..color = const Color(0xFF1565C0),
      );
      _label(
        canvas,
        String.fromCharCode(Icons.home.codePoint),
        TextStyle(
          fontFamily: Icons.home.fontFamily,
          package: Icons.home.fontPackage,
          color: Colors.white,
          fontSize: 36,
        ),
      );
    });
    if (!mounted) return;
    if (depot != null) setState(() => _icons[0] = depot);
    // Road access: a small hollow teal ring, unlike the filled numbered pins.
    final access = await _icon((canvas) {
      canvas.drawCircle(
        const Offset(32, 32),
        26,
        Paint()..color = Colors.white,
      );
      canvas.drawCircle(
        const Offset(32, 32),
        22,
        Paint()..color = roadAccessMarkerColor,
      );
      canvas.drawCircle(
        const Offset(32, 32),
        11,
        Paint()..color = Colors.white,
      );
    }, size: 26);
    if (!mounted) return;
    if (access != null) setState(() => _icons[_roadAccessIcon] = access);
    final count = routingRows(widget.route['stops'] ?? []).length;
    for (var number = 1; number <= count; number++) {
      final icon = await _icon((canvas) {
        canvas.drawCircle(
          const Offset(32, 32),
          29,
          Paint()..color = Colors.white,
        );
        canvas.drawCircle(
          const Offset(32, 32),
          25,
          Paint()..color = pickupMarkerColor,
        );
        _label(
          canvas,
          '$number',
          const TextStyle(
            color: Colors.white,
            fontSize: 25,
            fontWeight: FontWeight.bold,
          ),
        );
      });
      if (!mounted) return;
      if (icon != null) setState(() => _icons[number] = icon);
    }
    // Shared location: a rounded pill showing every stop number ("2, 3").
    for (final group in pickupPinGroups(widget.route).where((g) => g.shared)) {
      final painter = TextPainter(
        text: TextSpan(
          text: group.label,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 25,
            fontWeight: FontWeight.bold,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      final width = (painter.width + 30).ceil().clamp(64, 192);
      final icon = await _icon((canvas) {
        final outer = RRect.fromRectAndRadius(
          Rect.fromLTWH(3, 3, width - 6.0, 58),
          const Radius.circular(29),
        );
        canvas.drawRRect(outer, Paint()..color = Colors.white);
        canvas.drawRRect(outer.deflate(4), Paint()..color = pickupMarkerColor);
        painter.paint(
          canvas,
          Offset(width / 2 - painter.width / 2, 32 - painter.height / 2),
        );
      }, pixelWidth: width);
      if (!mounted) return;
      if (icon != null) setState(() => _groupIcons[group.label] = icon);
    }
  }

  void _showSharedStops(PickupPinGroup group) {
    if (!mounted) return;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => SharedPickupStopsSheet(group: group),
    );
  }

  @override
  Widget build(BuildContext context) {
    final markers = proposedMarkers(
      widget.route,
      _icons,
      groupIcons: _groupIcons,
      onSharedPinTap: _showSharedStops,
    );
    if (markers.isEmpty) {
      return const Text('Map coordinates unavailable for this saved response.');
    }
    if (widget.geometryMapBuilder == null && widget.mapBuilder != null) {
      return widget.mapBuilder!(markers);
    }
    final geometry = _visibleGeometry;
    final polylines = routePolylines(
      geometry,
      primary: Theme.of(context).colorScheme.primary,
    );
    final access = roadAccessMarkers(widget.route, geometry, _icons);
    final allMarkers = {...markers, ...access};
    final state = _fetches
        ? routeGeometryState(geometry, loading: _loading, failed: _failed)
        : RouteGeometryState.unavailable;
    final note = routeGeometryMessage(state);
    final map =
        widget.geometryMapBuilder?.call(allMarkers, polylines) ??
        SizedBox(
          height: 280,
          child: Listener(
            // Any touch inside the map stops automatic camera fitting.
            onPointerDown: (_) => _camera.userInteracted(),
            child: buildRouteGoogleMap(
              markers: allMarkers,
              polylines: polylines,
              onMapCreated: (controller) {
                _controller = controller;
                _fit();
              },
            ),
          ),
        );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        map,
        RouteMapLegend(
          showRoadAccess: access.isNotEmpty,
          showRoute: polylines.isNotEmpty,
          showSharedLocation: pickupPinGroups(
            widget.route,
          ).any((group) => group.shared),
        ),
        if (note != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: Text(
                    note,
                    key: const Key('route-geometry-note'),
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
                if (state == RouteGeometryState.readFailed)
                  TextButton(
                    key: const Key('route-geometry-retry'),
                    onPressed: _retry,
                    child: const Text('Retry'),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

class ProposedRouteView extends StatefulWidget {
  const ProposedRouteView({
    super.key,
    required this.candidate,
    required this.fleet,
    required this.tasks,
    this.descriptions = const {},
    this.mapBuilder,
    this.photoResolver,
    this.geometryLoader,
    this.geometryKey,
    this.geometryMapBuilder,
  });
  final Map<String, dynamic> candidate;
  final List<Map<String, dynamic>> fleet, tasks;
  final Map<String, Map<String, dynamic>> descriptions;
  final RoutingMapBuilder? mapBuilder;

  /// Owner-scoped verified road geometry of this proposal, per vehicle ID.
  /// Null: markers only.
  final Future<Map<String, RouteGeometry>> Function()? geometryLoader;

  /// Changes when the page re-reads the server or the account changes; the
  /// geometry is then read again. Ordinary rebuilds keep the current path.
  final Object? geometryKey;
  final RoutingGeometryMapBuilder? geometryMapBuilder;
  final Future<String> Function(String path)? photoResolver;
  @override
  State<ProposedRouteView> createState() => _ProposedRouteViewState();
}

class _ProposedRouteViewState extends State<ProposedRouteView> {
  int? _selectedMap;
  Future<Map<String, RouteGeometry>>? _geometries;
  String value(Object? v) => v is num ? v.toStringAsFixed(2) : 'Unavailable';

  @override
  void didUpdateWidget(covariant ProposedRouteView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.candidate['snapshot_id'] != widget.candidate['snapshot_id'] ||
        oldWidget.candidate['candidate_id'] !=
            widget.candidate['candidate_id']) {
      _selectedMap = null;
      _geometries = null;
    }
    if (oldWidget.geometryKey != widget.geometryKey ||
        (oldWidget.geometryLoader == null) != (widget.geometryLoader == null)) {
      _geometries = null;
    }
  }

  /// Geometry of one vehicle route, only when its legs follow exactly the
  /// displayed stop order.
  Future<RouteGeometry?> _vehicleGeometry(Map<String, dynamic> route) async {
    final read = _geometries ??= widget.geometryLoader!();
    final Map<String, RouteGeometry> all;
    try {
      all = await read;
    } catch (_) {
      // Let Retry (or the next vehicle map) read again.
      if (identical(_geometries, read)) _geometries = null;
      rethrow;
    }
    final geometry = all[route['vehicle_id']];
    final order = [
      for (final stop in routingRows(route['stops'] ?? [])) stop['task_id'],
    ];
    if (geometry == null ||
        geometry.stopOrder.length != order.length ||
        geometry.stopOrder.indexed.any((e) => e.$2 != order[e.$1])) {
      return null;
    }
    return geometry;
  }

  String _referenceLine(Map<String, dynamic> pickup) {
    final facts = pickupReferenceFacts(pickup);
    if (facts.isEmpty) return 'Reference unavailable';
    return [
      for (final fact in facts.entries) '${fact.key} ${fact.value}',
    ].join(' · ');
  }

  Widget? _operatingCost(
    BuildContext context,
    Map<String, dynamic> metrics,
    int vehicleCount,
  ) {
    // The validator aggregates the rates and distances from the sealed plan.
    final costs = {
      'Fixed cost': metrics['fixed_cost'],
      'Distance-based cost': metrics['distance_cost'],
      'Total estimated cost': metrics['total_cost'],
    };
    if (costs.values.any(
      (cost) => cost is! num || !cost.isFinite || cost < 0,
    )) {
      return null;
    }
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('Estimated Operating Cost', style: geoTitleStyle(context)),
            if (vehicleCount > 1) Text('Across $vehicleCount vehicles'),
            const SizedBox(height: 8),
            for (final cost in costs.entries)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: Text(cost.key)),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        'RM ${value(cost.value)}',
                        textAlign: TextAlign.end,
                      ),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 4),
            Text(
              'Based on configured vehicle rates. Actual expenses may vary.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final candidate = widget.candidate;
    final proposed = routingRows(
      candidate['methods'],
    ).where((method) => method['method'] == 'proposed').firstOrNull;
    if (proposed == null) {
      return const Text('Proposed route unavailable.');
    }
    final plan = routingObject(proposed['plan']);
    final validation = routingObject(proposed['validation']);
    final metrics = routingObject(validation['metrics']);
    final routes = routingRows(plan['routes']);
    final attested = candidate['validation_status'] == 'ATTESTED';
    final valid = validation['valid'] == true && validation['feasible'] == true;
    final outcome = candidate['outcome'];
    final status = plan['status'];
    final rawUnserved = plan['unserved_tasks'];
    final unserved = rawUnserved is List ? rawUnserved : const [];
    final full =
        status == 'COMPLETE' &&
        attested &&
        valid &&
        rawUnserved is List &&
        unserved.isEmpty;
    final partial = status == 'PARTIAL';
    final cost =
        attested && outcome == 'CANDIDATE_READY' && valid && routes.isNotEmpty
        ? _operatingCost(context, metrics, routes.length)
        : null;
    final pickups = {
      for (final pickup in widget.tasks) pickup['task_id']: pickup,
    };
    final presentation = routingObject(candidate['presentation'] ?? {});
    final bound =
        presentation['version'] == 'geolock.proposed-display.v1' &&
        candidate['snapshot_id'] is String &&
        presentation['snapshot_id'] == candidate['snapshot_id'];
    final displays = {
      if (bound)
        for (final route in routingRows(presentation['routes'] ?? []))
          route['vehicle_id']: route,
    };
    final vehicles = [
      for (final route in routes)
        _vehicleDetails(route, displays[route['vehicle_id']], pickups),
    ];
    final stops = vehicles.fold<int>(
      0,
      (sum, route) => sum + route.stops.length,
    );
    final served =
        _pickupCount(
          metrics['served_pickup_task_count'] ?? metrics['served_count'],
        ) ??
        (plan['routes'] is List ? stops : null);
    final missed = rawUnserved is List ? unserved.length : null;
    final loads = vehicles.map((route) => route.load);
    final totalLoad = vehicles.isNotEmpty && loads.every((load) => load != null)
        ? loads.whereType<num>().fold<num>(0, (sum, load) => sum + load)
        : null;
    final reasons = {
      for (final pair in (plan['unserved_reasons'] as List? ?? []))
        if (pair is List && pair.length == 2) pair[0]: _unservedReason(pair[1]),
    };
    final noFeasible =
        outcome == 'INFEASIBLE' ||
        status == 'INFEASIBLE' ||
        status == 'NO_FEASIBLE_PLAN';
    final coverageMessage = switch ((partial, full, served, missed)) {
      (true, _, final int included, final int unserved) =>
        'Includes $included of ${included + unserved} admitted pickup tasks. Review unserved pickups before proceeding.',
      (true, _, _, _) =>
        'Some admitted pickup tasks are unserved. Review them before proceeding.',
      (_, true, _, _) => 'All admitted pickup tasks are included.',
      _ when status == 'OPTIMISATION_TIMEOUT' =>
        'Planning timed out before finding a route.',
      _ when status == 'ROUTE_UNAVAILABLE' =>
        'A road connection needed for planning is unavailable.',
      _ when status == 'NO_VALID_TASKS' =>
        'No pickup tasks were admitted to this proposal.',
      _ when noFeasible => 'No feasible route was found.',
      _ => null,
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _ProposalCard(
          key: const Key('proposal-summary'),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text('Proposed route', style: geoTitleStyle(context)),
                  if (partial || full)
                    GeoStatusChip(
                      partial ? 'Partial coverage' : 'Full coverage',
                      tone: partial ? GeoTone.info : GeoTone.success,
                    ),
                ],
              ),
              const SizedBox(height: 8),
              DonationFactGrid(
                facts: {
                  'Route status': _proposalStatus(outcome, status),
                  'Optimisation': _optimisationStatus(
                    plan['optimization_status'],
                  ),
                  'Pickup stops': '$stops',
                  'Served pickups': served?.toString() ?? 'Unavailable',
                  'Unserved pickups': missed?.toString() ?? 'Unavailable',
                  'Total distance': _measurement(
                    metrics['total_travel_km'],
                    'km',
                  ),
                  'Estimated duration': _measurement(
                    metrics['total_route_minutes'],
                    'min',
                  ),
                  'Assigned load': _measurement(totalLoad, 'kg'),
                  if (vehicles.isNotEmpty)
                    'Vehicle': vehicles.length == 1
                        ? vehicles.single.label
                        : '${vehicles.length} vehicles',
                },
              ),
              const SizedBox(height: 8),
              if (coverageMessage != null) Text(coverageMessage),
              Text(
                candidate['saved_result_display_only'] == true
                    ? 'Saved proposal. Eligibility and departure must be checked again before authorization.'
                    : 'This proposal is not yet authorized.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              if (!noFeasible && (!attested || !valid))
                const Text('Route checks are unconfirmed.'),
              if (plan['timeout'] == true &&
                  vehicles.isNotEmpty &&
                  plan['optimization_status'] != 'OPTIMAL')
                const Text(
                  'The solver reached its time limit. Optimality was not confirmed.',
                ),
            ],
          ),
        ),
        if (unserved.isNotEmpty)
          _ProposalCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Unserved Pickups (${unserved.length})',
                  style: geoTitleStyle(context),
                ),
                for (final id in unserved) ...[
                  const Divider(height: 16),
                  Text(
                    _displayText(pickups[id]?['title']) ??
                        _displayText(widget.descriptions[id]?['title']) ??
                        'Pickup',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  // The same HB-/DN- reference as My Claims (never a task UUID).
                  Text(
                    _referenceLine({
                      ...?widget.descriptions[id],
                      ...?pickups[id],
                    }),
                    key: ValueKey('unserved-reference-$id'),
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  if (reasons[id] case final reason?) Text(reason),
                ],
              ],
            ),
          ),
        ?cost,
        for (final (index, vehicle) in vehicles.indexed) ...[
          GeoSectionTitle(
            vehicles.length == 1 ? 'Stop details' : vehicle.label,
          ),
          if (vehicles.length > 1)
            _ProposalCard(
              child: DonationFactGrid(
                facts: {
                  'Distance': _measurement(vehicle.distance, 'km'),
                  'Estimated duration': _measurement(vehicle.duration, 'min'),
                  'Assigned load': _measurement(vehicle.load, 'kg'),
                },
              ),
            ),
          for (final (i, stop) in vehicle.stops.indexed)
            _ProposalCard(
              key: ValueKey('proposed-stop-$index-$i'),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      if (stop['thumbnail_path'] case final String path)
                        if (widget.photoResolver case final resolve?) ...[
                          PickupThumbnail(path: path, resolve: resolve),
                          const SizedBox(width: 8),
                        ],
                      Expanded(
                        child: Text(
                          'Stop ${i + 1}',
                          style: geoTitleStyle(context),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  DonationFactGrid(
                    facts: {
                      if (stop['source_type'] == 'HUB_BATCH')
                        'Batch': stop['display_name'] as String
                      else
                        'Donation': stop['display_name'] as String,
                      ...pickupReferenceFacts(stop),
                      'Pickup type': pickupType(stop['source_type']),
                      'Weight': _measurement(stop['load_kg'], 'kg'),
                      'Road node':
                          _displayText(stop['road_node_id']) ?? 'Unavailable',
                    },
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Address',
                    style: Theme.of(context).textTheme.labelSmall,
                  ),
                  Text(stop['display_address'] as String),
                ],
              ),
            ),
          if (proposedMarkers(vehicle.map, {}).isNotEmpty)
            _ProposalCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Route map', style: geoTitleStyle(context)),
                  OutlinedButton.icon(
                    key: ValueKey('select-route-map-$index'),
                    onPressed: () => setState(() {
                      _selectedMap = _selectedMap == index ? null : index;
                    }),
                    icon: const Icon(Icons.map_outlined),
                    label: Text(
                      _selectedMap == index ? 'Hide map' : 'View map',
                    ),
                  ),
                  if (_selectedMap == index) ...[
                    const SizedBox(height: 6),
                    ProposedRouteMap(
                      key: ValueKey('${candidate['snapshot_id']}-$index'),
                      route: vehicle.map,
                      mapBuilder: widget.mapBuilder,
                      geometryMapBuilder: widget.geometryMapBuilder,
                      geometryKey:
                          '${candidate['candidate_id']}|$index|'
                          '${widget.geometryKey}',
                      geometryLoader: widget.geometryLoader == null
                          ? null
                          : () => _vehicleGeometry(routes[index]),
                    ),
                  ],
                ],
              ),
            ),
        ],
        if (vehicles.isNotEmpty &&
            vehicles.every((v) => proposedMarkers(v.map, {}).isEmpty))
          const _ProposalCard(
            child: Text('Map coordinates unavailable for this proposal.'),
          ),
      ],
    );
  }

  ({
    String label,
    num? load,
    Object? distance,
    num? duration,
    List<Map<String, dynamic>> stops,
    Map<String, dynamic> map,
  })
  _vehicleDetails(
    Map<String, dynamic> route,
    Map<String, dynamic>? display,
    Map<Object?, Map<String, dynamic>> pickups,
  ) {
    final stops = routingRows(route['stops']);
    var displayStops = routingRows(display?['stops'] ?? []);
    // Use coordinates only when they match the exact ordered proposal stops.
    if (displayStops.length != stops.length ||
        stops.indexed.any((entry) {
          final (i, stop) = entry;
          return displayStops[i]['task_id'] != stop['task_id'] ||
              '${displayStops[i]['road_node_id']}' != '${stop['road_node_id']}';
        })) {
      display = null;
      displayStops = [];
    }
    final vehicle = widget.fleet
        .where((v) => v['vehicle_id'] == route['vehicle_id'])
        .firstOrNull;
    final load =
        display?['total_load_kg'] ?? stops.lastOrNull?['cumulative_load_kg'];
    final departure = route['departure_us'];
    final returned = route['return_us'];
    final mapStops = [
      for (final (i, stop) in stops.indexed)
        _stopDisplay(
          stop,
          i < displayStops.length ? displayStops[i] : null,
          pickups[stop['task_id']],
        ),
    ];
    return (
      label:
          _displayText(display?['vehicle_label']) ??
          _displayText(vehicle?['vehicle_label']) ??
          'Assigned vehicle',
      load: load is num && load.isFinite && load >= 0 ? load : null,
      distance: display?['total_distance_km'],
      duration: returned is num && departure is num
          ? (returned - departure) / 60000000
          : null,
      stops: mapStops,
      map: {...?display, 'stops': mapStops},
    );
  }

  Map<String, dynamic> _stopDisplay(
    Map<String, dynamic> stop,
    Map<String, dynamic>? display,
    Map<String, dynamic>? task,
  ) {
    final detail = widget.descriptions[stop['task_id']];
    final claim = task == null ? null : ClaimCard.fromJson(task);
    final path = claim?.primaryImagePath;
    final pickup = {
      ...?task,
      ...?detail,
      ...stop,
      ...?display,
      'title': task?['title'] ?? detail?['title'],
    };
    return {
      ...pickup,
      'load_kg':
          display?['load_kg'] ?? task?['load_kg'] ?? task?['listing_weight_kg'],
      'display_name': pickupTitle(pickup),
      'display_address': routeDisplayAddress(detail?['pickup_address']),
      if (claim?.isValidActive == true && path != null && path.isNotEmpty)
        'thumbnail_path': path,
    };
  }
}

class _ProposalCard extends StatelessWidget {
  const _ProposalCard({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Card(
    child: Padding(padding: const EdgeInsets.all(12), child: child),
  );
}

String? _displayText(Object? value) {
  final text = value?.toString().trim();
  return text == null || text.isEmpty ? null : text;
}

int? _pickupCount(Object? value) =>
    value is num && value.isFinite && value >= 0 && value == value.round()
    ? value.toInt()
    : null;

String _measurement(Object? value, String unit) =>
    value is num && value.isFinite && value >= 0
    ? '${value.toStringAsFixed(2)} $unit'
    : 'Unavailable';

String _proposalStatus(Object? outcome, Object? status) =>
    switch ((outcome, status)) {
      ('CANDIDATE_READY', _) => 'Ready for review',
      (_, 'OPTIMISATION_TIMEOUT') => 'Planning timed out',
      (_, 'ROUTE_UNAVAILABLE') => 'Route unavailable',
      ('INFEASIBLE', _) ||
      (_, 'INFEASIBLE' || 'NO_FEASIBLE_PLAN') => 'No feasible route',
      (_, 'NO_VALID_TASKS' || 'NO_PICKUP_TASKS') => 'No pickups to plan',
      (_, 'NO_ELIGIBLE_VEHICLES') => 'No eligible vehicles',
      (_, 'COMPLETE' || 'PARTIAL') => 'Proposal available',
      _ => 'Status unavailable',
    };

String _optimisationStatus(Object? status) => switch (status) {
  'OPTIMAL' => 'Optimal',
  'FEASIBLE_UNPROVEN' => 'Feasible, optimality unconfirmed',
  'INFEASIBLE' => 'Infeasible',
  'NO_FEASIBLE_SOLUTION' => 'No feasible solution found',
  'NOT_CLAIMED' || 'NOT_REPORTED' || null => 'Unavailable',
  _ => 'Status unavailable',
};

String? _unservedReason(Object? reason) => switch (reason) {
  'PARTIAL' || 'COMPLETE' => 'Not included in this proposal.',
  'CAPACITY' || 'CAPACITY_LIMIT' => 'Vehicle capacity limit.',
  'TIME_WINDOW' => 'Outside the pickup window.',
  'LEASE_EXPIRES' => 'Claim expires before pickup can be completed.',
  'MAX_DURATION' => 'Exceeds the maximum route duration.',
  'ROUTE_UNAVAILABLE' => 'Road route unavailable.',
  'INFEASIBLE' || 'NO_FEASIBLE_PLAN' => 'No feasible route was found.',
  'OPTIMISATION_TIMEOUT' => 'Planning reached its time limit.',
  _ => null,
};
