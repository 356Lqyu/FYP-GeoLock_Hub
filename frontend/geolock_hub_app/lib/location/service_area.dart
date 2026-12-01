import 'dart:math' as math;

/// Display-only outline of the GeoLock Hub service area (Kuala Lumpur,
/// Selangor and Putrajaya), used to word an unroutable location result.
///
/// It is the coverage polygon of the approved road-network snapshot
/// OSM-OPS-20261018-KLSEL (`supabase/road_network/output/
/// operational_road_coverage.sql`), simplified to 121 points with a
/// 0.004° tolerance. It never decides whether a location is accepted: the
/// database checks coverage and the 500 m road snap itself. Update it together
/// with the road-network snapshot.
class ServiceArea {
  const ServiceArea._();

  static const regionNames = 'Kuala Lumpur, Selangor and Putrajaya';

  /// Points this far outside the simplified outline are certainly outside the
  /// real coverage: the simplification moves the border by less than 500 m.
  static const clearMarginM = 2000.0;

  /// Outline vertices as (latitude, longitude).
  static const outline = <(double, double)>[
    (3.83807, 100.795782),
    (3.851595, 100.814424),
    (3.851264, 100.845388),
    (3.842808, 100.840569),
    (3.861057, 100.939452),
    (3.853822, 100.945343),
    (3.833281, 100.943327),
    (3.80628, 100.976245),
    (3.786333, 100.965341),
    (3.773155, 100.968442),
    (3.773155, 100.983325),
    (3.792766, 100.993763),
    (3.800233, 101.019808),
    (3.78424, 101.035053),
    (3.785712, 101.058462),
    (3.75313, 101.061718),
    (3.776333, 101.092465),
    (3.750572, 101.104351),
    (3.747937, 101.081717),
    (3.730315, 101.080683),
    (3.737137, 101.094171),
    (3.733493, 101.109364),
    (3.752588, 101.132773),
    (3.73016, 101.145537),
    (3.735974, 101.15887),
    (3.715174, 101.174941),
    (3.722796, 101.196852),
    (3.70936, 101.215197),
    (3.716673, 101.240467),
    (3.711066, 101.249458),
    (3.677864, 101.252456),
    (3.668252, 101.265633),
    (3.673678, 101.306303),
    (3.689517, 101.337463),
    (3.703314, 101.347075),
    (3.720548, 101.34506),
    (3.76623, 101.325061),
    (3.787728, 101.334053),
    (3.794472, 101.3617),
    (3.788968, 101.380303),
    (3.769176, 101.392395),
    (3.756851, 101.410586),
    (3.746852, 101.442005),
    (3.715639, 101.46159),
    (3.693703, 101.496368),
    (3.675926, 101.510631),
    (3.676856, 101.524894),
    (3.688819, 101.543239),
    (3.763982, 101.606078),
    (3.77176, 101.626851),
    (3.715742, 101.668141),
    (3.693858, 101.7316),
    (3.668949, 101.771649),
    (3.588489, 101.813972),
    (3.553194, 101.805497),
    (3.541154, 101.786222),
    (3.499502, 101.765603),
    (3.425786, 101.785911),
    (3.373257, 101.764983),
    (3.289154, 101.830302),
    (3.265279, 101.883993),
    (3.259905, 101.922182),
    (3.249053, 101.933499),
    (3.221277, 101.945747),
    (3.179444, 101.945437),
    (3.142522, 101.961715),
    (3.08945, 101.955979),
    (3.037076, 101.964505),
    (3.01762, 101.942026),
    (2.965943, 101.931329),
    (2.939407, 101.902545),
    (2.880832, 101.888489),
    (2.87104, 101.879963),
    (2.856777, 101.855106),
    (2.866234, 101.783741),
    (2.862823, 101.759505),
    (2.738154, 101.772579),
    (2.670793, 101.739971),
    (2.641389, 101.73532),
    (2.620667, 101.723693),
    (2.59585, 101.721201),
    (2.593041, 101.75107),
    (2.570912, 101.737877),
    (2.567709, 101.705253),
    (2.59888, 101.661669),
    (2.607909, 101.61065),
    (2.635091, 101.527697),
    (2.670133, 101.479782),
    (2.772468, 101.407425),
    (2.791509, 101.38524),
    (2.804843, 101.30189),
    (2.832771, 101.261605),
    (2.851883, 101.256469),
    (2.873599, 101.263363),
    (2.899414, 101.251057),
    (2.935444, 101.264098),
    (2.949438, 101.242524),
    (2.969952, 101.236408),
    (2.996319, 101.241441),
    (3.005663, 101.221948),
    (3.03539, 101.206992),
    (3.074128, 101.227979),
    (3.086223, 101.260203),
    (3.080348, 101.280805),
    (3.095764, 101.304492),
    (3.119922, 101.293761),
    (3.259685, 101.270749),
    (3.299065, 101.227357),
    (3.31805, 101.216415),
    (3.337802, 101.176698),
    (3.423063, 101.117019),
    (3.456891, 101.083727),
    (3.522448, 101.046717),
    (3.586119, 101.030358),
    (3.599928, 101.019667),
    (3.666432, 100.914158),
    (3.73415, 100.865829),
    (3.748132, 100.811992),
    (3.76727, 100.789295),
    (3.782613, 100.782528),
    (3.80821, 100.783572),
  ];

  /// True only when ([latitude], [longitude]) is clearly outside the service
  /// area. Points near the border return false, so the caller falls back to
  /// the generic "no reachable road" wording.
  static bool isClearlyOutside(double latitude, double longitude) {
    if (_contains(latitude, longitude)) return false;
    return _distanceToOutlineM(latitude, longitude) > clearMarginM;
  }

  static bool _contains(double lat, double lon) {
    var inside = false;
    for (var i = 0, j = outline.length - 1; i < outline.length; j = i++) {
      final (yi, xi) = outline[i];
      final (yj, xj) = outline[j];
      if ((yi > lat) != (yj > lat) &&
          lon < (xj - xi) * (lat - yi) / (yj - yi) + xi) {
        inside = !inside;
      }
    }
    return inside;
  }

  /// Distance in metres to the nearest outline edge (equirectangular
  /// approximation, accurate to a few metres at this size).
  static double _distanceToOutlineM(double lat, double lon) {
    final kx = 111320 * math.cos(lat * math.pi / 180);
    const ky = 110540.0;
    var best = double.infinity;
    for (var i = 0, j = outline.length - 1; i < outline.length; j = i++) {
      final ax = (outline[j].$2 - lon) * kx;
      final ay = (outline[j].$1 - lat) * ky;
      final dx = (outline[i].$2 - lon) * kx - ax;
      final dy = (outline[i].$1 - lat) * ky - ay;
      final lengthSquared = dx * dx + dy * dy;
      var t = lengthSquared == 0 ? 0.0 : -(ax * dx + ay * dy) / lengthSquared;
      if (t < 0) t = 0;
      if (t > 1) t = 1;
      final px = ax + t * dx;
      final py = ay + t * dy;
      best = math.min(best, math.sqrt(px * px + py * py));
    }
    return best;
  }
}
