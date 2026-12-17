import 'dart:async';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../l10n/app_localizations.dart';
import '../models/place.dart';
import '../models/profile.dart';
import '../models/route.dart';
import '../models/units.dart';
import '../utils/formatting.dart';
import '../providers/services.dart';
import '../providers/settings.dart';
import '../providers/location.dart';
import '../services/valhalla_service.dart';
import '../utils/enforcement.dart';
import '../utils/msi.dart';
import '../utils/timed_speed_limits.dart';
import '../utils/temporary_speed_limits.dart';
import 'announcer.dart';
import 'lane_choice.dart';
import 'simulation.dart';
import 'voice.dart';
import 'route_tracker.dart';

/// What navigation says and shows in the user's language. The screen builds
/// this from the translations; the notifier has no context of its own.
class NavTexts {
  const NavTexts({
    required this.language,
    required this.notificationHeading,
    required this.notificationBody,
    required this.recalculating,
    required this.fasterRoute,
    required this.withDistance,
    required this.warning,
  });

  /// For the voice, for example 'nl-NL'.
  final String language;

  /// The persistent notification on Android while navigation is running.
  final String notificationHeading;
  final String notificationBody;
  final String recalculating;
  final String Function(int minutesFaster) fasterRoute;
  final String Function(double meters, String sentence) withDistance;

  /// "Caution: accident in 2 kilometers." for an incident on the route.
  final String Function(String kind, double meters) warning;

  /// [language] as Valhalla knows it ('nl-NL', 'en-US'). With [sharing] the
  /// notification says the location is sent to your own server.
  factory NavTexts.of(
    AppLocalizations l,
    String language,
    String destination, {
    bool sharing = false,
  }) {
    final numberFormat = NumberFormat('#0.#', language.replaceAll('-', '_'));
    // From 975 m it is a kilometer: rounded to 50 m that would be "1000
    // meters".
    String spoken(double meters) => displayUnits == Units.imperial
        ? _spokenImperial(l, numberFormat, meters)
        : meters < 975
        // To 50 m: "in 437 meters" sounds like a measurement error.
        ? l.spokenMeters(max(50, (meters / 50).round() * 50))
        : l.spokenKilometers(numberFormat.format(meters / 1000));
    return NavTexts(
      language: language,
      notificationHeading: l.navigationNotificationTitle(destination),
      notificationBody: sharing
          ? l.navigationNotificationSharing
          : l.navigationNotificationText,
      recalculating: l.recalculating,
      fasterRoute: l.fasterRoute,
      warning: (kind, meters) => l.warningOnRoute(
        switch (kind) {
          'accident' => l.incidentAccident,
          'breakdown' => l.incidentBreakdown,
          'bridge' => l.incidentBridge,
          _ => l.incidentObstacle,
        }.toLowerCase(),
        spoken(meters),
      ),
      withDistance: (meters, sentence) => l.inDistance(
        spoken(meters),
        // "In 400 meters turn left", not "... Turn left".
        sentence.isEmpty
            ? sentence
            : sentence[0].toLowerCase() + sentence.substring(1),
      ),
    );
  }
}

/// "500 feet", "half a mile" as a number: "0.5 miles", "1 mile", "2.5 miles".
String _spokenImperial(AppLocalizations l, NumberFormat format, double meters) {
  final miles = meters / 1609.344;
  if (miles < 0.19) {
    final feet = meters * 3.28084;
    return l.spokenFeet(max(100, (feet / 100).round() * 100));
  }
  return l.spokenMiles(format.format(miles));
}

/// A faster route that traffic produced en route; the user decides.
class Suggestion {
  const Suggestion(this.route, this.secondsFaster, this.expires);

  final RouteOption route;
  final double secondsFaster;

  /// Without a choice it expires then, and the current route stays.
  final DateTime expires;

  /// The road that makes the difference: the longest maneuver with a name, for
  /// "via N303" (the road number if it has one).
  String? get via {
    Maneuver? longest;
    for (final m in route.maneuvers) {
      if (m.streets.isNotEmpty &&
          (longest == null || m.meters > longest.meters)) {
        longest = m;
      }
    }
    final streets = longest?.streets;
    return streets == null ? null : mainRoadNumber(streets) ?? streets.first;
  }
}

class NavigationState {
  const NavigationState({
    required this.route,
    required this.destinations,
    this.status,
    this.fix,
    this.muted = false,
    this.recalculating = false,
    this.rerouteFailed = false,
    this.gpsLost = false,
    this.arrived = false,
    this.suggestion,
    this.limit,
    this.limitSource = LimitSource.osm,
    this.lanes,
    this.matrix,
    this.camera,
    this.section,
  });

  final RouteOption route;

  /// What's still ahead: the waypoints and the destination.
  final List<Place> destinations;
  final NavStatus? status;
  final LocationFix? fix;
  final bool muted;
  final bool recalculating;

  /// Off the route and no new one could be fetched (no connection, or no way
  /// from here): the old route is still what's shown.
  final bool rerouteFailed;

  /// No fix for a while (a tunnel, a parking garage): what's on screen is
  /// where you were, not where you are.
  final bool gpsLost;
  final bool arrived;
  final Suggestion? suggestion;

  /// The speed limit here (km/h), or null if unknown.
  final int? limit;

  /// Where [limit] comes from.
  final LimitSource limitSource;

  /// The lanes that belong in the header (see [chooseLanes]), and how far away
  /// that intersection is. Null if there's nothing to choose (yet).
  final LaneChoice? lanes;

  /// The MSI signs on the next gantry that shows something, per lane from left
  /// to right (see [Gantry]), and how far away it is.
  final ({double ahead, List<String> perLane})? matrix;

  /// The next speed camera, red light camera or average speed check on the
  /// route, within warning distance (car only).
  final CameraAhead? camera;

  /// Inside an average speed check: what's left of it and your average
  /// since its start (null if you didn't drive in at the start).
  final SectionProgress? section;

  NavigationState copyWith({
    RouteOption? route,
    List<Place>? destinations,
    NavStatus? status,
    LocationFix? fix,
    bool? muted,
    bool? recalculating,
    bool? rerouteFailed,
    bool? gpsLost,
    bool? arrived,
    Suggestion? Function()? suggestion,
    int? Function()? limit,
    LimitSource? limitSource,
    LaneChoice? Function()? lanes,
    ({double ahead, List<String> perLane})? Function()? matrix,
    CameraAhead? Function()? camera,
    SectionProgress? Function()? section,
  }) => NavigationState(
    route: route ?? this.route,
    destinations: destinations ?? this.destinations,
    status: status ?? this.status,
    fix: fix ?? this.fix,
    muted: muted ?? this.muted,
    recalculating: recalculating ?? this.recalculating,
    rerouteFailed: rerouteFailed ?? this.rerouteFailed,
    gpsLost: gpsLost ?? this.gpsLost,
    arrived: arrived ?? this.arrived,
    suggestion: suggestion != null ? suggestion() : this.suggestion,
    limit: limit != null ? limit() : this.limit,
    limitSource: limitSource ?? this.limitSource,
    lanes: lanes != null ? lanes() : this.lanes,
    matrix: matrix != null ? matrix() : this.matrix,
    camera: camera != null ? camera() : this.camera,
    section: section != null ? section() : this.section,
  );
}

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

/// Null while not navigating.
class NavigationNotifier extends Notifier<NavigationState?> {
  RouteTracker? _tracker;
  Announcer? _announcer;
  ProviderSubscription<LocationFix?>? _fixes;
  Timer? _fasterTimer;
  CancelToken? _inFlight;
  DateTime _lastRecalculation = DateTime(0);

  Timer? _suggestionExpiry;

  /// Incidents (accident, breakdown, object) on the current route, in order of
  /// where they are; and which have already been announced.
  List<({String id, double along, String kind})> _incidents = const [];
  final _warned = <String>{};
  ProviderSubscription<Map<String, dynamic>?>? _layerSubscription;

  /// Speed cameras and sections on the current route; see [camerasOnRoute].
  CamerasOnRoute _cameras = CamerasOnRoute.empty;
  ProviderSubscription<Map<String, dynamic>?>? _camerasSubscription;

  /// Where and when you drove into the current section, for the average.
  ({String id, double along, DateTime time})? _sectionEntry;

  /// Speed limit and OSM way per stretch of the current route (see
  /// [ValhallaService.speedLimits]); empty until they're in.
  List<StretchLimit> _limits = const [];

  /// The gantries with MSI signs above the route, from the traffic layer.
  List<Gantry> _gantries = const [];

  /// Temporary speed limit per stretch of the route (roadworks, event), from
  /// the traffic layer; see [temporarySpeedLimits].
  List<int?> _temporary = const [];

  /// The intersections with lanes on the current route, in order along the
  /// route (see [ValhallaService.lanes]); empty until they're in. Their
  /// `notBefore` comes from [_sideRoads], once those are in too.
  List<LaneJunction> _lanes = const [];

  /// The side roads along the current route (see [ValhallaService.attributes]),
  /// or null until they're in.
  List<({double along, bool right})>? _sideRoads;

  /// Rejected routes (by length), so as not to keep suggesting the same one.
  final _rejected = <int>{};

  /// How long a suggestion stays up without a choice.
  static const suggestionDuration = Duration(seconds: 45);

  /// How far along the current route each waypoint lies (every destination
  /// but the last), in order. Valhalla gets them as `through`, which has no
  /// arrival maneuver, so this is how a passed one is recognised.
  List<double> _viaAlong = const [];

  /// "Recalculating route." is said once per time you leave the route, not on
  /// every attempt while there's no connection.
  bool _saidRecalculating = false;

  /// Fires when no fix has come in for [gpsLostAfter].
  Timer? _gpsWatch;

  /// Without a fix for this long, the screen says so. A phone gives one per
  /// second; in a tunnel there are none.
  @visibleForTesting
  static Duration gpsLostAfter = const Duration(seconds: 10);

  /// Counts the starts: whatever is still waiting from an earlier one sees
  /// that it has been overtaken.
  int _run = 0;
  late NavTexts _texts;
  late Profile _profile;

  /// A recalculation en route at most this often: in a place without a route
  /// (a car park) it would otherwise happen every second.
  static const _pauseBetweenRecalculations = Duration(seconds: 10);

  /// A route asked for en route gets this long. The general timeout is a
  /// minute, and while one recalculation waits no other starts: a request
  /// caught in a dead zone would hold up the next one long after the
  /// connection is back.
  @visibleForTesting
  static Duration requestTimeout = const Duration(seconds: 15);

  /// Further than this from the route at the start: recalculate right away.
  static const _farFromStart = 150.0;

  /// For the car: check this often whether traffic makes a faster route
  /// available (the importer refreshes traffic just as often).
  static const trafficInterval = Duration(minutes: 5);

  /// Captured at the start: ref may no longer be used during cleanup.
  Voice? _voiceAtStart;
  bool _active = false;

  @override
  NavigationState? build() {
    ref.onDispose(() => _cleanUp(provider: false));
    return null;
  }

  Voice get _voice => _voiceAtStart ?? ref.read(voiceProvider);

  Future<void> start({
    required RouteOption route,
    required List<Place> destinations,
    required NavTexts texts,
  }) async {
    _cleanUp();
    final run = ++_run;
    _rejected.clear();
    _warned.clear();
    _active = true;
    _voiceAtStart = ref.read(voiceProvider);
    _texts = texts;
    _profile = ref.read(settingsProvider).profile;
    _newRoute(route, destinations);
    await WakelockPlus.enable().catchError((Object _) {});
    // A speech engine that doesn't answer must not hold up the navigation.
    await _voice
        .begin(texts.language)
        .timeout(const Duration(seconds: 5))
        .catchError((Object _) {});
    // Stopped (or started again) while the voice was getting ready: turning
    // on the background location and the traffic polling now would leave them
    // on with nothing to turn them off.
    if (run != _run || !_active) return;
    ref.read(locationProvider.notifier).navigation((
      title: texts.notificationHeading,
      text: texts.notificationBody,
    ));
    // New traffic data (every minute en route): check again what's on the
    // route. Also when the layer is off on the map.
    ref.read(enRouteProvider.notifier).apply(true);
    _layerSubscription = ref.listen(
      trafficLayerProvider.select((v) => v.value),
      (_, layer) {
        if (state case final now?) _readLayer(now.route, layer);
      },
      fireImmediately: true,
    );
    // The cameras don't change during a trip, but the setting may.
    _camerasSubscription = ref.listen(
      enforcementProvider.select((v) => v.value),
      (_, layer) {
        if (state case final now?) _readCameras(now.route, layer);
      },
      fireImmediately: true,
    );
    // Speed limits by time of day: fetch once, then from memory.
    ref.read(timedSpeedLimitsProvider);
    _fixes = ref.listen(locationProvider.select((t) => t.fix), (_, fix) {
      if (fix != null) _onFix(fix);
    }, fireImmediately: true);
    if (_profile == Profile.car && ref.read(settingsProvider).liveTraffic) {
      _fasterTimer = Timer.periodic(trafficInterval, (_) => searchFaster());
    }
  }

  void stop() {
    _cleanUp();
    state = null;
  }

  void mute(bool muted) {
    if (muted) _voice.stop();
    state = state?.copyWith(muted: muted);
  }

  /// [provider]: also return the location stream to normal. Not when disposing
  /// the provider itself; ref can't be used then.
  void _cleanUp({bool provider = true}) {
    _fixes?.close();
    _fixes = null;
    _layerSubscription?.close();
    _layerSubscription = null;
    _camerasSubscription?.close();
    _camerasSubscription = null;
    _fasterTimer?.cancel();
    _fasterTimer = null;
    _suggestionExpiry?.cancel();
    _suggestionExpiry = null;
    _gpsWatch?.cancel();
    _gpsWatch = null;
    _inFlight?.cancel();
    if (!_active) return;
    _active = false;
    WakelockPlus.disable().catchError((Object _) {});
    _voiceAtStart?.stop().catchError((Object _) {});
    if (provider) {
      ref.read(locationProvider.notifier).navigation(null);
      ref.read(enRouteProvider.notifier).apply(false);
    }
  }

  void _newRoute(RouteOption route, List<Place> destinations) {
    _saidRecalculating = false;
    _limits = const [];
    _temporary = const [];
    _gantries = const [];
    _fetchLimits(route);
    _lanes = const [];
    _sideRoads = null;
    _fetchLanes(route);
    _incidents = const [];
    _cameras = CamerasOnRoute.empty;
    _sectionEntry = null;
    final tracker = _tracker = RouteTracker(route);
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
    _announcer = Announcer(route, _profile, withDistance: _texts.withDistance);
    final source = ref.read(locationSourceProvider);
    if (source is SimulationSource) source.drive(route);
    state = NavigationState(
      route: route,
      destinations: destinations,
      fix: state?.fix,
      muted: state?.muted ?? false,
    );
    _readLayer(route, ref.read(trafficLayerProvider).value);
    _readCameras(route, ref.read(enforcementProvider).value);
  }

  /// Which cameras are on the route; only for the car.
  void _readCameras(RouteOption route, Map<String, dynamic>? layer) {
    final tracker = _tracker;
    if (tracker == null || !identical(tracker.route, route)) return;
    _cameras = _profile == Profile.car && layer != null
        ? camerasOnRoute(tracker, layer)
        : CamerasOnRoute.empty;
  }

  /// A section you drove into less than this after its start: the average
  /// is worth showing.
  static const _sectionEntryMargin = 150.0;

  /// The camera ahead and the section you're in, at [status].
  ({CameraAhead? camera, SectionProgress? section}) _camerasAt(
    NavStatus status,
    LocationFix fix,
  ) {
    final section = _cameras.sectionAt(status.along);
    if (section == null) {
      _sectionEntry = null;
      return (
        camera: _cameras.next(status.along, _warnDistance),
        section: null,
      );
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

  /// What in the traffic layer matters for the route: incidents, temporary
  /// speed limits and MSI signs.
  void _readLayer(RouteOption route, Map<String, dynamic>? layer) {
    _readIncidents(route, layer);
    _temporary = temporarySpeedLimits(route.points, layer);
    final tracker = _tracker;
    if (tracker != null && identical(tracker.route, route)) {
      _gantries = gantriesOnRoute(tracker, layer);
    }
  }

  /// Which incidents from the traffic layer are on this route: within 30 m of
  /// the line, and on your side of the road (an accident on the other
  /// carriageway of the motorway is close by too). An open bridge has no
  /// side.
  void _readIncidents(RouteOption route, Map<String, dynamic>? layer) {
    final tracker = _tracker;
    if (layer == null || tracker == null || !identical(tracker.route, route)) {
      return;
    }
    final found = <({String id, double along, String kind})>[];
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
    // Gone from the layer: a bridge that opens again later is news again.
    _warned.retainAll({for (final incident in found) incident.id});
  }

  /// How far ahead an incident on the route is announced.
  double get _warnDistance => switch (_profile) {
    Profile.car => 2000,
    Profile.bike => 500,
    Profile.walk => 200,
  };

  /// The speed limit here. The MSI signs above the road take precedence (red
  /// ring); otherwise the lower of a temporary one (roadworks) and the normal
  /// one, where the normal one may depend on the time of day (130 after
  /// 19:00).
  ({int? kmh, LimitSource source}) _limit(NavStatus status) {
    if (msiLimit(_gantries, status.along) case final msi?) {
      return (kmh: msi, source: LimitSource.msi);
    }
    final segment = status.segment;
    final stretch = segment < _limits.length
        ? _limits[segment]
        : (limit: null, way: null);
    final times =
        ref.read(timedSpeedLimitsProvider).value ?? TimedSpeedLimits.empty;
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

  /// In the background: the speed limits along the route (car only).
  Future<void> _fetchLimits(RouteOption route) async {
    final valhalla = ref.read(valhallaProvider);
    if (valhalla == null || _profile != Profile.car) return;
    final attributes = await valhalla
        .attributes(route.points, _profile)
        .catchError((Object _) => null);
    final tracker = _tracker;
    // A different route in the meantime: this one no longer applies.
    if (attributes == null ||
        tracker == null ||
        !identical(state?.route, route) ||
        !identical(tracker.route, route)) {
      return;
    }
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

  /// In the background: the lanes along the route (car only).
  Future<void> _fetchLanes(RouteOption route) async {
    final valhalla = ref.read(valhallaProvider);
    if (valhalla == null || _profile != Profile.car) return;
    final advice = await valhalla
        .lanes(route.points, _profile)
        .catchError((Object _) => null);
    final tracker = _tracker;
    if (advice == null ||
        tracker == null ||
        !identical(state?.route, route) ||
        !identical(tracker.route, route)) {
      return;
    }
    final along = tracker.alongOf([for (final a in advice) a.position]);
    _lanes = _withSideRoads([
      for (final (i, a) in advice.indexed)
        if (along[i] != null)
          (along: along[i]!, notBefore: 0.0, perLane: a.perLane),
    ]);
  }

  void _onFix(LocationFix fix) {
    final now = state, tracker = _tracker, announcer = _announcer;
    if (now == null || tracker == null || announcer == null || now.arrived) {
      return;
    }
    final status = tracker.track(fix);
    _gpsWatch?.cancel();
    _gpsWatch = Timer(gpsLostAfter, _noFix);
    // The first fix is far from the start ("from" was another address): don't
    // read out that route first, get a new one from here right away.
    if (now.status == null &&
        status.deviation > _farFromStart &&
        DateTime.now().difference(_lastRecalculation) >
            _pauseBetweenRecalculations) {
      state = now.copyWith(status: status, fix: fix, gpsLost: false);
      _recalculate(fix);
      return;
    }
    if (!now.muted) {
      for (final sentence in announcer.at(status, fix.speed ?? 0)) {
        _voice.say(sentence);
      }
      // An accident or breakdown ahead of you on the route: once.
      for (final incident in _incidents) {
        final ahead = incident.along - status.along;
        if (ahead < 0) continue;
        if (ahead > _warnDistance) break;
        if (_warned.add(incident.id)) {
          _voice.say(_texts.warning(incident.kind, ahead));
        }
      }
    }
    // Past a waypoint: it no longer belongs in the next recalculation. The
    // destination itself always stays.
    var destinations = now.destinations;
    if (!status.offRoute && status.deviation < RouteTracker.maxDeviation) {
      var passed = 0;
      while (passed < _viaAlong.length &&
          passed < destinations.length - 1 &&
          status.along >= _viaAlong[passed] - RouteTracker.arrivalRadius) {
        passed++;
      }
      if (passed > 0) {
        destinations = destinations.sublist(passed);
        _viaAlong = _viaAlong.sublist(passed);
      }
    }
    if (!status.offRoute) _saidRecalculating = false;
    final limit = _limit(status);
    final cameras = _camerasAt(status, fix);
    state = now.copyWith(
      status: status,
      fix: fix,
      arrived: status.arrived,
      // A faster route is no use once you're there.
      suggestion: status.arrived ? () => null : null,
      gpsLost: false,
      // Back on the route: the old one is the right one again.
      rerouteFailed: status.offRoute && now.rerouteFailed,
      destinations: destinations,
      limit: () => limit.kmh,
      limitSource: limit.source,
      matrix: () => nextGantry(_gantries, status.along),
      camera: () => cameras.camera,
      section: () => cameras.section,
      lanes: () => chooseLanes(
        _lanes,
        along: status.along,
        maneuver: tracker.toManeuver(status.next),
        speed: fix.speed,
      ),
    );
    if (status.arrived) {
      // Done: no more screen-on and no background service. The screen keeps
      // showing "arrived" until you dismiss it.
      _fixes?.close();
      _fixes = null;
      _fasterTimer?.cancel();
      _gpsWatch?.cancel();
      _suggestionExpiry?.cancel();
      // A recalculation still under way would put a new route on screen
      // that nothing follows anymore.
      _inFlight?.cancel();
      // No longer en route either: the traffic layer goes back to its slow
      // pace (or stops), and location sharing sends what is left and ends.
      _layerSubscription?.close();
      _layerSubscription = null;
      _camerasSubscription?.close();
      _camerasSubscription = null;
      WakelockPlus.disable().catchError((Object _) {});
      ref.read(locationProvider.notifier).navigation(null);
      ref.read(enRouteProvider.notifier).apply(false);
      return;
    }
    if (status.offRoute &&
        !now.recalculating &&
        DateTime.now().difference(_lastRecalculation) >
            _pauseBetweenRecalculations) {
      if (!now.muted && !_saidRecalculating) {
        _saidRecalculating = true;
        _voice.say(_texts.recalculating);
      }
      _recalculate(fix);
    }
  }

  void _noFix() {
    final now = state;
    if (now == null || now.arrived || now.gpsLost) return;
    state = now.copyWith(gpsLost: true);
  }

  /// Every few minutes, for the car: is there a clearly faster way from here
  /// now? Then a suggestion; only the user switches ([acceptSuggestion]).
  ///
  /// Both times are computed the same way -- the rest of the current route and
  /// the new one, both along their line with current traffic -- so a
  /// difference is really down to traffic and not to the calculation method.
  @visibleForTesting
  Future<void> searchFaster() async {
    final now = state;
    final valhalla = ref.read(valhallaProvider);
    final tracker = _tracker;
    final status = now?.status, fix = now?.fix;
    if (now == null ||
        valhalla == null ||
        tracker == null ||
        status == null ||
        fix == null ||
        now.recalculating ||
        now.arrived ||
        now.suggestion != null) {
      return;
    }
    final cancel = _inFlight = CancelToken();
    final settings = ref.read(settingsProvider);
    final deadline = Timer(requestTimeout, cancel.cancel);
    try {
      final routes = await valhalla.route(
        [fix.point, for (final target in now.destinations) target.point],
        _profile,
        language: _texts.language,
        liveTraffic: settings.liveTraffic,
        avoidMotorways: settings.avoidMotorways,
        avoidTolls: settings.avoidTolls,
        avoidFerries: settings.avoidFerries,
        alternatives: false,
        withDelay: false,
        heading: fix.heading,
        cancel: cancel,
      );
      if (routes.isEmpty || cancel.isCancelled) return;
      final newValue = routes.first;
      if (_rejected.contains(_key(newValue))) return;
      final (currentTime, newTime) = await (
        valhalla.travelTime(
          tracker.rest(status),
          _profile,
          live: true,
          cancel: cancel,
        ),
        valhalla.travelTime(
          newValue.points,
          _profile,
          live: true,
          cancel: cancel,
        ),
      ).wait;
      final current = state;
      if (currentTime == null ||
          newTime == null ||
          current == null ||
          current.arrived ||
          cancel.isCancelled) {
        return;
      }
      final gain = currentTime - newTime;
      // Only for a real gain: two minutes, and at least a tenth.
      if (gain < 120 || gain < currentTime * 0.1) return;
      state = current.copyWith(
        suggestion: () =>
            Suggestion(newValue, gain, DateTime.now().add(suggestionDuration)),
      );
      if (!current.muted) {
        _voice.say(_texts.fasterRoute((gain / 60).round()));
      }
      _suggestionExpiry?.cancel();
      _suggestionExpiry = Timer(suggestionDuration, ignoreSuggestion);
    } on DioException {
      // No network: try again next time.
    } on RouteError {
      // No route from here: the current one stays.
    } on ParallelWaitError {
      // One of the two travel times failed (or navigation stopped meanwhile).
    } catch (error, stack) {
      // An answer that isn't a route. This runs on a timer: nobody else
      // catches it.
      debugPrint('search for a faster route failed: $error\n$stack');
    } finally {
      deadline.cancel();
    }
  }

  /// "Take": the suggested route from now on.
  void acceptSuggestion() {
    final now = state, suggestion = now?.suggestion;
    if (now == null || suggestion == null || now.arrived) return;
    _suggestionExpiry?.cancel();
    _newRoute(suggestion.route, now.destinations);
    if (state?.fix case final latest?) _onFix(latest);
  }

  /// A stop en route (fuel, groceries): before the rest of the destinations,
  /// with a new route from here. False if that route couldn't be fetched; the
  /// stop is then not added, so what's on screen stays what you drive.
  Future<bool> addStop(Place stop) async {
    final now = state, fix = now?.fix;
    if (now == null || fix == null || now.arrived) return false;
    return _recalculate(fix, stop: stop);
  }

  /// The next waypoint is dropped: straight on to what comes after it.
  Future<bool> skipStop() async {
    final now = state, fix = now?.fix;
    if (now == null || fix == null || now.arrived) return false;
    if (now.destinations.length < 2) return false;
    return _recalculate(fix, skip: true);
  }

  /// "Ignore", or nothing chosen for 45 seconds: the current route stays, and
  /// this one won't come up again.
  void ignoreSuggestion() {
    final now = state, suggestion = now?.suggestion;
    if (now == null || suggestion == null) return;
    _suggestionExpiry?.cancel();
    _rejected.add(_key(suggestion.route));
    state = now.copyWith(suggestion: () => null);
  }

  /// Two routes from (almost) the same place with the same length to 100 m are
  /// the same way for this purpose.
  static int _key(RouteOption route) => (route.meters / 100).round();

  /// A new route from [fix] to what's still ahead; with [stop] first, or
  /// with [skip] without the next waypoint. True if the new route is in.
  Future<bool> _recalculate(
    LocationFix fix, {
    Place? stop,
    bool skip = false,
  }) async {
    final now = state;
    final valhalla = ref.read(valhallaProvider);
    if (now == null || valhalla == null) return false;
    _lastRecalculation = DateTime.now();
    // Whatever was still under way (a search for a faster route, an earlier
    // recalculation) is about the old route.
    _inFlight?.cancel();
    final cancel = _inFlight = CancelToken();
    state = now.copyWith(recalculating: true);
    final settings = ref.read(settingsProvider);
    List<Place> ahead(List<Place> destinations) => [
      ?stop,
      ...destinations.skip(skip && destinations.length > 1 ? 1 : 0),
    ];
    var done = false;
    final deadline = Timer(requestTimeout, cancel.cancel);
    try {
      final routes = await valhalla.route(
        [fix.point, for (final target in ahead(now.destinations)) target.point],
        _profile,
        language: _texts.language,
        liveTraffic: settings.liveTraffic,
        avoidMotorways: settings.avoidMotorways,
        avoidTolls: settings.avoidTolls,
        avoidFerries: settings.avoidFerries,
        alternatives: false,
        withDelay: false,
        heading: fix.heading,
        cancel: cancel,
      );
      final current = state;
      if (cancel.isCancelled ||
          current == null ||
          current.arrived ||
          routes.isEmpty) {
        return false;
      }
      _suggestionExpiry?.cancel();
      _newRoute(routes.first, ahead(current.destinations));
      done = true;
      // Apply the latest fix right away, otherwise nothing shows until the next.
      if (state?.fix case final latest?) _onFix(latest);
      return true;
    } on DioException {
      // No network: the old route stays, try again in ten seconds.
      return false;
    } on RouteError {
      return false;
    } catch (error, stack) {
      // An answer that isn't a route: the same as no answer.
      debugPrint('recalculation failed: $error\n$stack');
      return false;
    } finally {
      // Whatever went wrong, "recalculating" must not stay on: nothing is
      // recalculated while it is. Unless a newer one took over meanwhile.
      deadline.cancel();
      if (!done && identical(_inFlight, cancel)) {
        final latest = state;
        state = latest?.copyWith(
          recalculating: false,
          // A stop that couldn't be added is reported where it was asked;
          // after arrival there is nothing left to reroute.
          rerouteFailed: stop == null && !skip && !latest.arrived,
        );
      }
    }
  }
}

final navigationProvider =
    NotifierProvider<NavigationNotifier, NavigationState?>(
      NavigationNotifier.new,
    );
