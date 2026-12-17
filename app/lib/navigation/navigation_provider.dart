import 'dart:async';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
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
import '../utils/msi.dart';
import '../utils/timed_speed_limits.dart';
import 'announcer.dart';
import 'lane_choice.dart';
import 'simulation.dart';
import 'voice.dart';
import 'route_data.dart';
import 'route_tracker.dart';

export 'route_data.dart' show CameraAhead, LimitSource, SectionProgress;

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

/// Null while not navigating.
class NavigationNotifier extends Notifier<NavigationState?> {
  /// The route being driven and what lies along it; a new one per route.
  RouteData? _data;
  Announcer? _announcer;
  ProviderSubscription<LocationFix?>? _fixes;
  Timer? _fasterTimer;
  CancelToken? _inFlight;
  DateTime _lastRecalculation = DateTime(0);

  Timer? _suggestionExpiry;

  /// Which incidents on the route have already been announced. For the
  /// whole trip, not per route: the same accident is still there after a
  /// recalculation.
  final _warned = <String>{};
  ProviderSubscription<Map<String, dynamic>?>? _layerSubscription;
  ProviderSubscription<Map<String, dynamic>?>? _camerasSubscription;

  /// Rejected routes (by length), so as not to keep suggesting the same one.
  final _rejected = <int>{};

  /// How long a suggestion stays up without a choice.
  static const suggestionDuration = Duration(seconds: 45);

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
        if (state != null) _readLayer(layer);
      },
      fireImmediately: true,
    );
    // The cameras don't change during a trip, but the setting may.
    _camerasSubscription = ref.listen(
      enforcementProvider.select((v) => v.value),
      (_, layer) {
        if (state != null) _data?.readCameras(layer);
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
    final data = _data = RouteData(route, _profile, destinations);
    if (ref.read(valhallaProvider) case final valhalla?) data.fetch(valhalla);
    _announcer = Announcer(route, _profile, withDistance: _texts.withDistance);
    final source = ref.read(locationSourceProvider);
    if (source is SimulationSource) source.drive(route);
    state = NavigationState(
      route: route,
      destinations: destinations,
      fix: state?.fix,
      muted: state?.muted ?? false,
    );
    _readLayer(ref.read(trafficLayerProvider).value);
    data.readCameras(ref.read(enforcementProvider).value);
  }

  /// What in the traffic layer matters for the current route.
  void _readLayer(Map<String, dynamic>? layer) {
    final data = _data;
    if (data == null) return;
    data.readLayer(layer);
    // Gone from the layer: a bridge that opens again later is news again.
    // Without a layer nothing is known to be gone.
    if (layer != null) {
      _warned.retainAll({for (final incident in data.incidents) incident.id});
    }
  }

  /// How far ahead an incident on the route is announced.
  double get _warnDistance => switch (_profile) {
    Profile.car => 2000,
    Profile.bike => 500,
    Profile.walk => 200,
  };

  void _onFix(LocationFix fix) {
    final now = state, data = _data, announcer = _announcer;
    if (now == null || data == null || announcer == null || now.arrived) {
      return;
    }
    final status = data.tracker.track(fix);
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
      for (final incident in data.incidents) {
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
      final passed = data.passVias(
        status.along,
        atMost: destinations.length - 1,
      );
      if (passed > 0) destinations = destinations.sublist(passed);
    }
    if (!status.offRoute) _saidRecalculating = false;
    final limit = data.limitAt(
      status,
      ref.read(timedSpeedLimitsProvider).value ?? TimedSpeedLimits.empty,
    );
    final cameras = data.camerasAt(status, fix, warnDistance: _warnDistance);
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
      matrix: () => data.matrixAt(status.along),
      camera: () => cameras.camera,
      section: () => cameras.section,
      lanes: () => data.lanesAt(status, fix.speed),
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
    final tracker = _data?.tracker;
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
