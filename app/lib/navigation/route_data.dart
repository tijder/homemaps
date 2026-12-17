import 'dart:math';

import 'package:maplibre_gl/maplibre_gl.dart';

import '../models/place.dart';
import '../models/profile.dart';
import '../models/route.dart';
import '../providers/location.dart';
import '../services/valhalla_service.dart';
import '../utils/enforcement.dart';
import '../utils/msi.dart';
import '../utils/temporary_speed_limits.dart';
import '../utils/timed_speed_limits.dart';
import 'lane_choice.dart';
import 'route_tracker.dart';

typedef CameraAhead = ({CameraKind kind, double ahead, int? maxspeed});

typedef SectionProgress = ({double remaining, int? averageKmh, int? maxspeed});

/// Where the speed limit en route comes from.
enum LimitSource {
  /// The fixed limit from OSM.
  osm,

  /// A limit that depends on the time of day (130 after 19:00).
  timeOfDay,

  /// A temporary limit for roadworks or an event (NDW).
  roadworks,

  /// The MSI signs above the road (red ring).
  msi,
}

/// An incident (accident, breakdown, object, open bridge) on the route.
typedef RouteIncident = ({String id, double along, String kind});

/// Everything that is known about one route being driven: its tracker and
/// what lies along it. A new route gets a new one, so nothing of the old
/// route is left behind, and an answer that comes in for a route that has
/// been replaced lands in an object nobody reads anymore.
class RouteData {
  RouteData(this.route, this.profile, List<Place> destinations)
    : tracker = RouteTracker(route) {
    // A place may lie well off the road Valhalla snapped it to (a shop behind
    // its car park), so any distance counts. One that isn't found at all
    // counts as the end of the route: it's never passed before that.
    _viaAlong = [
      for (final along in tracker.alongOf([
        for (final via in destinations.take(max(0, destinations.length - 1)))
          via.point,
      ], within: double.infinity))
        along ?? tracker.length,
    ];
  }

  final RouteOption route;
  final Profile profile;
  final RouteTracker tracker;

  /// Incidents on the route, in order of where they are.
  List<RouteIncident> get incidents => _incidents;
  List<RouteIncident> _incidents = const [];

  /// Speed cameras and sections on the route; see [camerasOnRoute].
  CamerasOnRoute _cameras = CamerasOnRoute.empty;

  /// Where and when you drove into the current section, for the average.
  ({String id, double along, DateTime time})? _sectionEntry;

  /// Speed limit and OSM way per stretch of the route (see
  /// [ValhallaService.attributes]); empty until they're in.
  List<StretchLimit> _limits = const [];

  /// The gantries with MSI signs above the route, from the traffic layer.
  List<Gantry> _gantries = const [];

  /// Temporary speed limit per stretch of the route (roadworks, event), from
  /// the traffic layer; see [temporarySpeedLimits].
  List<int?> _temporary = const [];

  /// The intersections with lanes on the route, in order along the route
  /// (see [ValhallaService.lanes]); empty until they're in. Their `notBefore`
  /// comes from [_sideRoads], once those are in too.
  List<LaneJunction> _lanes = const [];

  /// The side roads along the route (see [ValhallaService.attributes]), or
  /// null until they're in.
  List<({double along, bool right})>? _sideRoads;

  /// How far along the route each waypoint lies (every destination but the
  /// last), in order. Valhalla gets them as `through`, which has no arrival
  /// maneuver, so this is how a passed one is recognised.
  late List<double> _viaAlong;

  /// A section you drove into less than this after its start: the average
  /// is worth showing.
  static const _sectionEntryMargin = 150.0;

  /// In the background: the speed limits and the lanes along the route (car
  /// only).
  void fetch(ValhallaService valhalla) {
    if (profile != Profile.car) return;
    _fetchLimits(valhalla);
    _fetchLanes(valhalla);
  }

  Future<void> _fetchLimits(ValhallaService valhalla) async {
    final attributes = await valhalla
        .attributes(route.points, profile)
        .catchError((Object _) => null);
    if (attributes == null) return;
    _limits = attributes.limits;
    final along = tracker.alongOf([
      for (final road in attributes.sideRoads) road.position,
    ]);
    _sideRoads = [
      for (final (i, road) in attributes.sideRoads.indexed)
        if (along[i] != null) (along: along[i]!, right: road.right),
    ];
    _lanes = _withSideRoads(_lanes);
  }

  Future<void> _fetchLanes(ValhallaService valhalla) async {
    final advice = await valhalla
        .lanes(route.points, profile)
        .catchError((Object _) => null);
    if (advice == null) return;
    final along = tracker.alongOf([for (final a in advice) a.position]);
    _lanes = _withSideRoads([
      for (final (i, a) in advice.indexed)
        if (along[i] != null)
          (along: along[i]!, notBefore: 0.0, perLane: a.perLane),
    ]);
  }

  /// Each junction's `notBefore`: the last side road before it (and after the
  /// junction before it) to the side of its correct lanes. Nothing changes as
  /// long as the side roads aren't in.
  List<LaneJunction> _withSideRoads(List<LaneJunction> junctions) {
    final roads = _sideRoads;
    if (roads == null) return junctions;
    var previous = 0.0;
    return [
      for (final junction in junctions)
        () {
          final right = laneSide(junction.perLane);
          var notBefore = 0.0;
          if (right != null) {
            for (final road in roads) {
              if (road.along <= previous || road.along >= junction.along) {
                continue;
              }
              if (road.right == right) notBefore = max(notBefore, road.along);
            }
          }
          previous = junction.along;
          return (
            along: junction.along,
            notBefore: notBefore,
            perLane: junction.perLane,
          );
        }(),
    ];
  }

  /// Which cameras are on the route; only for the car.
  void readCameras(Map<String, dynamic>? layer) {
    _cameras = profile == Profile.car && layer != null
        ? camerasOnRoute(tracker, layer)
        : CamerasOnRoute.empty;
  }

  /// What in the traffic layer matters for the route: incidents, temporary
  /// speed limits and MSI signs. Without a layer the incidents stay as they
  /// were.
  void readLayer(Map<String, dynamic>? layer) {
    _readIncidents(layer);
    _temporary = temporarySpeedLimits(route.points, layer);
    _gantries = gantriesOnRoute(tracker, layer);
  }

  /// Which incidents from the traffic layer are on this route: within 30 m of
  /// the line, and on your side of the road (an accident on the other
  /// carriageway of the motorway is close by too). An open bridge has no
  /// side.
  void _readIncidents(Map<String, dynamic>? layer) {
    if (layer == null) return;
    final found = <RouteIncident>[];
    for (final feature in (layer['features'] as List? ?? const [])) {
      if (feature is! Map) continue;
      final props = (feature['properties'] as Map?) ?? const {};
      final kind = props['kind'];
      final geometry = feature['geometry'] as Map?;
      if (kind is! String ||
          !const {
            'accident',
            'breakdown',
            'obstacle',
            'bridge',
          }.contains(kind) ||
          geometry?['type'] != 'Point') {
        continue;
      }
      final c = (geometry!['coordinates'] as List).cast<num>();
      final position = tracker.locate(LatLng(c[1].toDouble(), c[0].toDouble()));
      final heading = props['bearing'];
      if (position.distance > 30) continue;
      if (heading is num &&
          angleDiff(heading.toDouble(), position.heading) > 90) {
        continue;
      }
      found.add((
        // Not the feature's id: that is its place in the whole layer, and
        // it shifts with every jam that comes or goes elsewhere. The same
        // accident would be announced again after each refresh.
        id:
            '$kind:${c[0].toStringAsFixed(5)},'
            '${c[1].toStringAsFixed(5)}',
        along: position.along,
        kind: kind,
      ));
    }
    found.sort((a, b) => a.along.compareTo(b.along));
    _incidents = found;
  }

  /// How many of the first [atMost] waypoints lie behind [along]. They are
  /// forgotten here: the next call counts from the one after them.
  int passVias(double along, {required int atMost}) {
    var passed = 0;
    while (passed < _viaAlong.length &&
        passed < atMost &&
        along >= _viaAlong[passed] - RouteTracker.arrivalRadius) {
      passed++;
    }
    if (passed > 0) _viaAlong = _viaAlong.sublist(passed);
    return passed;
  }

  /// The speed limit at [status]. The MSI signs above the road take
  /// precedence (red ring); otherwise the lower of a temporary one
  /// (roadworks) and the normal one, where the normal one may depend on the
  /// time of day (130 after 19:00, see [times]).
  ({int? kmh, LimitSource source}) limitAt(
    NavStatus status,
    TimedSpeedLimits times,
  ) {
    if (msiLimit(_gantries, status.along) case final msi?) {
      return (kmh: msi, source: LimitSource.msi);
    }
    final segment = status.segment;
    final stretch = segment < _limits.length
        ? _limits[segment]
        : (limit: null, way: null);
    final now = times.limitAt(stretch.way, stretch.limit, DateTime.now());
    final normal = (
      kmh: now,
      source: now != stretch.limit ? LimitSource.timeOfDay : LimitSource.osm,
    );
    final work = segment < _temporary.length ? _temporary[segment] : null;
    if (work != null && (normal.kmh == null || work < normal.kmh!)) {
      return (kmh: work, source: LimitSource.roadworks);
    }
    return normal;
  }

  /// The MSI signs on the next gantry that shows something, from [along].
  ({double ahead, List<String> perLane})? matrixAt(double along) =>
      nextGantry(_gantries, along);

  /// The lanes that belong in the header at [status]; see [chooseLanes].
  LaneChoice? lanesAt(NavStatus status, double? speed) => chooseLanes(
    _lanes,
    along: status.along,
    maneuver: tracker.toManeuver(status.next),
    speed: speed,
  );

  /// The camera ahead (within [warnDistance]) and the section you're in, at
  /// [status].
  ({CameraAhead? camera, SectionProgress? section}) camerasAt(
    NavStatus status,
    LocationFix fix, {
    required double warnDistance,
  }) {
    final section = _cameras.sectionAt(status.along);
    if (section == null) {
      _sectionEntry = null;
      return (camera: _cameras.next(status.along, warnDistance), section: null);
    }
    var entry = _sectionEntry;
    if (entry == null || entry.id != section.id) {
      entry = _sectionEntry = (
        id: section.id,
        along: status.along,
        time: fix.time,
      );
    }
    final seconds = fix.time.difference(entry.time).inMilliseconds / 1000;
    final driven = status.along - entry.along;
    final measured =
        entry.along - section.start < _sectionEntryMargin && seconds >= 5;
    return (
      camera: null,
      section: (
        remaining: section.end - status.along,
        averageKmh: measured ? (driven / seconds * 3.6).round() : null,
        maxspeed: section.maxspeed,
      ),
    );
  }
}
