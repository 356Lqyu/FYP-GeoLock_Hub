import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import '../claim_card.dart';
import '../ui/donation_card_content.dart';
import '../ui/geolock_role_style.dart';
import 'ngo_routing_repository.dart';
import 'pickup_identity.dart';
import 'route_display_formatters.dart';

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

Set<Marker> proposedMarkers(
  Map<String, dynamic> route,
  Map<int, BitmapDescriptor> icons,
) {
  final result = <Marker>{};
  final depot = routingPoint(routingObject(route['depot'] ?? {}));
  if (depot != null) {
    result.add(
      Marker(
        markerId: const MarkerId('depot'),
        position: depot,
        icon: BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueBlue),
        infoWindow: const InfoWindow(title: 'NGO depot — start and return'),
      ),
    );
  }
  for (final (i, stop) in routingRows(route['stops'] ?? []).indexed) {
    final point = routingPoint(stop);
    if (point == null) continue;
    result.add(
      Marker(
        markerId: MarkerId('pickup-${i + 1}'),
        position: point,
        icon: icons[i + 1] ?? BitmapDescriptor.defaultMarker,
        infoWindow: InfoWindow(
          title: '${i + 1}. ${stop['display_name'] ?? stop['task_id']}',
          snippet: routeDisplayAddress(stop['display_address']),
        ),
      ),
    );
  }
  return result;
}

/// Markers only. No Directions request, route polyline or substituted costs.
class ProposedRouteMap extends StatefulWidget {
  const ProposedRouteMap({super.key, required this.route, this.mapBuilder});
  final Map<String, dynamic> route;
  final RoutingMapBuilder? mapBuilder;
  @override
  State<ProposedRouteMap> createState() => _ProposedRouteMapState();
}

class _ProposedRouteMapState extends State<ProposedRouteMap> {
  final Map<int, BitmapDescriptor> _icons = {};
  @override
  void initState() {
    super.initState();
    if (widget.mapBuilder == null &&
        proposedMarkers(widget.route, {}).isNotEmpty) {
      _numberIcons();
    }
  }

  Future<void> _numberIcons() async {
    final count = routingRows(widget.route['stops'] ?? []).length;
    for (var number = 1; number <= count; number++) {
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      canvas.drawCircle(
        const Offset(32, 32),
        29,
        Paint()..color = Colors.white,
      );
      canvas.drawCircle(
        const Offset(32, 32),
        25,
        Paint()..color = Colors.deepOrange,
      );
      final text = TextPainter(
        text: TextSpan(
          text: '$number',
          style: const TextStyle(
            color: Colors.white,
            fontSize: 25,
            fontWeight: FontWeight.bold,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      text.paint(canvas, Offset(32 - text.width / 2, 32 - text.height / 2));
      final picture = recorder.endRecording();
      final image = await picture.toImage(64, 64);
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      picture.dispose();
      if (!mounted) return;
      if (bytes != null) {
        setState(
          () => _icons[number] = BitmapDescriptor.bytes(
            bytes.buffer.asUint8List(),
            width: 40,
            height: 40,
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final markers = proposedMarkers(widget.route, _icons);
    if (markers.isEmpty) {
      return const Text('Map coordinates unavailable for this saved response.');
    }
    if (widget.mapBuilder != null) return widget.mapBuilder!(markers);
    return SizedBox(
      height: 280,
      child: GoogleMap(
        initialCameraPosition: CameraPosition(
          target: markers.first.position,
          zoom: 13,
        ),
        markers: markers,
        polylines: const <Polyline>{},
        myLocationEnabled: false,
        myLocationButtonEnabled: false,
        mapToolbarEnabled: false,
        zoomControlsEnabled: true,
        onMapCreated: (controller) {
          final points = markers.map((m) => m.position).toList();
          if (points.length < 2) return;
          final lats = points.map((p) => p.latitude).toList()..sort();
          final lons = points.map((p) => p.longitude).toList()..sort();
          if (lats.first == lats.last && lons.first == lons.last) return;
          controller.animateCamera(
            CameraUpdate.newLatLngBounds(
              LatLngBounds(
                southwest: LatLng(lats.first, lons.first),
                northeast: LatLng(lats.last, lons.last),
              ),
              48,
            ),
          );
        },
      ),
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
  });
  final Map<String, dynamic> candidate;
  final List<Map<String, dynamic>> fleet, tasks;
  final Map<String, Map<String, dynamic>> descriptions;
  final RoutingMapBuilder? mapBuilder;
  final Future<String> Function(String path)? photoResolver;
  @override
  State<ProposedRouteView> createState() => _ProposedRouteViewState();
}

class _ProposedRouteViewState extends State<ProposedRouteView> {
  int? _selectedMap;
  String value(Object? v) => v is num ? v.toStringAsFixed(2) : 'Unavailable';

  @override
  void didUpdateWidget(covariant ProposedRouteView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.candidate['snapshot_id'] != widget.candidate['snapshot_id'] ||
        oldWidget.candidate['candidate_id'] !=
            widget.candidate['candidate_id']) {
      _selectedMap = null;
    }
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
                  if (_displayText(id) case final reference?)
                    Text(
                      'Ref. ${reference.length > 8 ? '${reference.substring(0, 8)}…' : reference}',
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
                    const Text('Pickup and depot markers only.'),
                    const SizedBox(height: 6),
                    ProposedRouteMap(
                      key: ValueKey('${candidate['snapshot_id']}-$index'),
                      route: vehicle.map,
                      mapBuilder: widget.mapBuilder,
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
