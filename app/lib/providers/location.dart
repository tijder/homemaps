import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:geolocator/geolocator.dart';
import 'package:maplibre_gl/maplibre_gl.dart';

import 'settings.dart';

/// One position fix of the device.
@immutable
class LocationFix {
  const LocationFix({
    required this.point,
    required this.time,
    this.accuracy = 0,
    this.heading,
    this.speed,
    this.elevation,
    this.altitudeAccuracy,
    this.headingAccuracy,
  });

  final LatLng point;
  final DateTime time;

  /// Radius of the uncertainty, in meters.
  final double accuracy;

  /// Direction of travel in degrees (0 = north), or null if the device is
  /// stationary or doesn't know.
  final double? heading;

  /// In m/s, or null if unknown.
  final double? speed;

  /// Above sea level (m), or null if the device doesn't know.
  final double? elevation;

  /// In meters.
  final double? altitudeAccuracy;

  /// In degrees.
  final double? headingAccuracy;
}

enum LocationStatus {
  /// Not asked, or turned off by the user.
  off,

  /// Permission is being asked, or the first fix is in progress.
  searching,
  enabled,
  denied,

  /// Denied with "don't ask again": can only be undone in the settings.
  permanentlyDenied,

  /// The device's location services are off.
  serviceOff,

  /// Permission is there, but the device can't get a fix (indoors, or a
  /// computer without a location service). It keeps searching.
  notFound,
}

@immutable
class LocationState {
  const LocationState([this.status = LocationStatus.off, this.fix]);

  final LocationStatus status;

  /// The last fix; only when [status] is `enabled`.
  final LocationFix? fix;
}

enum PermissionAnswer { yes, no, never, serviceOff }

/// Where the fixes come from. Separate from the notifier so tests and the
/// navigation simulation can provide their own source.
abstract class LocationFixSource {
  /// Without asking: is there permission already?
  Future<PermissionAnswer> check();

  /// Asks the user if that is still possible.
  Future<PermissionAnswer> ask();

  /// [notification]: keep fetching alive with the screen off too: on Android
  /// with a persistent notification (foreground service), on iOS as background
  /// location. Null = foreground only.
  Stream<LocationFix> follow({
    required bool accurate,
    ({String title, String text})? notification,
  });
}

class GeolocatorSource implements LocationFixSource {
  const GeolocatorSource();

  static PermissionAnswer _translate(LocationPermission permission) =>
      switch (permission) {
        LocationPermission.always ||
        LocationPermission.whileInUse => PermissionAnswer.yes,
        LocationPermission.deniedForever => PermissionAnswer.never,
        _ => PermissionAnswer.no,
      };

  @override
  Future<PermissionAnswer> check() async {
    if (!await Geolocator.isLocationServiceEnabled()) {
      return PermissionAnswer.serviceOff;
    }
    return _translate(await Geolocator.checkPermission());
  }

  @override
  Future<PermissionAnswer> ask() async {
    final now = await check();
    if (now != PermissionAnswer.no) return now;
    return _translate(await Geolocator.requestPermission());
  }

  @override
  Stream<LocationFix> follow({
    required bool accurate,
    ({String title, String text})? notification,
  }) {
    final settings = kIsWeb
        ? WebSettings(
            accuracy: LocationAccuracy.high,
            maximumAge: Duration.zero,
          )
        : defaultTargetPlatform == TargetPlatform.android
        ? AndroidSettings(
            accuracy: LocationAccuracy.high,
            distanceFilter: accurate ? 2 : 5,
            intervalDuration: const Duration(seconds: 1),
            foregroundNotificationConfig: notification == null
                ? null
                : ForegroundNotificationConfig(
                    notificationTitle: notification.title,
                    notificationText: notification.text,
                    enableWakeLock: true,
                    setOngoing: true,
                  ),
          )
        : defaultTargetPlatform == TargetPlatform.iOS
        // With a notification (navigation) it continues with the screen off
        // too, like the foreground service on Android; iOS then shows the blue
        // location indicator.
        ? AppleSettings(
            accuracy: LocationAccuracy.high,
            distanceFilter: accurate ? 2 : 5,
            activityType: notification == null
                ? ActivityType.other
                : ActivityType.otherNavigation,
            pauseLocationUpdatesAutomatically: false,
            allowBackgroundLocationUpdates: notification != null,
            showBackgroundLocationIndicator: notification != null,
          )
        : LocationSettings(
            accuracy: LocationAccuracy.high,
            distanceFilter: accurate ? 2 : 5,
          );
    return Geolocator.getPositionStream(locationSettings: settings).map(
      (p) => LocationFix(
        point: LatLng(p.latitude, p.longitude),
        time: p.timestamp,
        accuracy: p.accuracy,
        // When stationary a heading is noise; on the web it is often NaN.
        heading: p.speed > 1 && p.heading.isFinite && p.heading >= 0
            ? p.heading
            : null,
        speed: p.speed.isFinite && p.speed >= 0 ? p.speed : null,
        // Without an accuracy the altitude is a meaningless 0 (web).
        elevation: p.altitudeAccuracy > 0 && p.altitude.isFinite
            ? p.altitude
            : null,
        altitudeAccuracy: p.altitudeAccuracy > 0 ? p.altitudeAccuracy : null,
        headingAccuracy:
            p.speed > 1 && p.headingAccuracy.isFinite && p.headingAccuracy > 0
            ? p.headingAccuracy
            : null,
      ),
    );
  }
}

/// Where the fixes come from: the device, or a simulation (see
/// `SimulationSource`) for testing navigation without driving. Tests override
/// it; the car's test drive switches it while the app runs.
class LocationSourceNotifier extends Notifier<LocationFixSource> {
  @override
  LocationFixSource build() => const GeolocatorSource();

  void use(LocationFixSource source) => state = source;
}

final locationSourceProvider =
    NotifierProvider<LocationSourceNotifier, LocationFixSource>(
      LocationSourceNotifier.new,
    );

/// Your own location. Only on after a tap by the user, never by itself at
/// startup -- unless you had it on last time and the permission is still
/// there: then without asking again.
class LocationNotifier extends Notifier<LocationState> {
  StreamSubscription<LocationFix>? _stream;
  AppLifecycleListener? _lifecycle;

  /// During navigation: more accurate, and on Android in the background too.
  ({String title, String text})? _navigation;
  bool _navigating = false;

  /// The app is not on screen: the stream only runs for navigation then.
  /// Read from the app's state when the first stream starts (see [_start]):
  /// an engine the car started has no window from the beginning, and no
  /// "hidden" ever follows to say so.
  bool _hidden = false;

  static bool _offScreen(AppLifecycleState? state) =>
      state == AppLifecycleState.detached ||
      state == AppLifecycleState.paused ||
      state == AppLifecycleState.hidden;

  /// A [turnOn] that is still asking for permission; a second tap joins it.
  Future<LocationFix?>? _turningOn;

  /// Who is waiting for the first fix (see [firstFix]).
  final _waiters = <Completer<LocationFix?>>[];

  @override
  LocationState build() {
    ref.onDispose(() {
      _stream?.cancel();
      _lifecycle?.dispose();
      _report(null);
    });
    // Another source (the car's test drive): the stream comes from there now.
    ref.listen(locationSourceProvider, (_, _) {
      if (_stream != null) {
        _stop();
        _start();
      }
    });
    if (ref.read(settingsProvider).locationEnabled) {
      Future.microtask(_resume);
    }
    return const LocationState();
  }

  Future<void> _resume() async {
    final source = ref.read(locationSourceProvider);
    if (await source.check() == PermissionAnswer.yes) {
      state = const LocationState(LocationStatus.searching);
      _start();
      // Without the phone's window (the car started the app): where you are
      // for the car's map, and then the GPS rests until something needs it.
      if (_hidden) await _firstFixThenRest();
    }
  }

  /// Asks for permission if needed and waits for the first fix (at most
  /// 20 s). Null if that fails; the reason is then in the state.
  Future<LocationFix?> turnOn() {
    // Only while the stream runs: with the app off screen it is stopped, and
    // the fix that's left is where you were then (the car's screen asks
    // while the phone is locked).
    if (state.fix case final fix? when _stream != null) {
      return Future.value(fix);
    }
    // Already (or still) searching: don't ask and start again, just wait.
    if (_stream != null) {
      state = const LocationState(LocationStatus.searching);
      return firstFix();
    }
    // The browser's permission question doesn't block the page: a second tap
    // while it is open must not start a second stream next to the first.
    return _turningOn ??= _turnOn().whenComplete(() => _turningOn = null);
  }

  Future<LocationFix?> _turnOn() async {
    state = const LocationState(LocationStatus.searching);
    final response = await ref.read(locationSourceProvider).ask();
    if (response != PermissionAnswer.yes) {
      state = LocationState(switch (response) {
        PermissionAnswer.never => LocationStatus.permanentlyDenied,
        PermissionAnswer.serviceOff => LocationStatus.serviceOff,
        _ => LocationStatus.denied,
      });
      return null;
    }
    _save(true);
    _start();
    return _firstFixThenRest();
  }

  /// Asked from off screen (the car) without navigating: one fix was what
  /// was needed, not a stream that keeps the GPS on in your pocket.
  Future<LocationFix?> _firstFixThenRest() async {
    final fix = await firstFix();
    if (_hidden && !_navigating) _stop();
    return fix;
  }

  void turnOff() {
    _stop();
    _save(false);
    state = const LocationState();
  }

  /// The current fix, or the next one if there isn't one yet.
  Future<LocationFix?> firstFix() async {
    if (state.fix case final fix?) return fix;
    if (state.status != LocationStatus.searching &&
        state.status != LocationStatus.notFound) {
      return null;
    }
    final done = Completer<LocationFix?>();
    _waiters.add(done);
    return done.future.timeout(
      const Duration(seconds: 20),
      onTimeout: () {
        _waiters.remove(done);
        // Keeps searching, but now honestly says it isn't working yet.
        if (state.status == LocationStatus.searching) {
          state = const LocationState(LocationStatus.notFound);
        }
        return null;
      },
    );
  }

  void _report(LocationFix? fix) {
    for (final done in _waiters) {
      if (!done.isCompleted) done.complete(fix);
    }
    _waiters.clear();
  }

  /// Navigation on or off: restart the stream, with other settings.
  void navigation(({String title, String text})? notification) {
    _navigating = notification != null;
    _navigation = notification;
    if (_stream != null) {
      _stop();
      // Navigation ended while off screen: nothing needs the location now.
      if (_navigating || !_hidden) _start();
    } else if (_navigating && _on) {
      // Started from the car with the phone locked: the stream was stopped
      // when the app left the screen, and navigation can't do without.
      _start();
    }
  }

  /// The location is on as far as the user is concerned, whether or not the
  /// stream happens to run.
  bool get _on =>
      state.status == LocationStatus.enabled ||
      state.status == LocationStatus.notFound ||
      state.status == LocationStatus.searching;

  void _start() {
    // Not in the foreground: stop, except during navigation. Back: continue.
    // Every change of state counts, not only hide and show: from "detached"
    // (no window yet, or the activity was closed) the app comes back without
    // a "show".
    if (_lifecycle == null) {
      _hidden = _offScreen(WidgetsBinding.instance.lifecycleState);
      _lifecycle = AppLifecycleListener(
        onStateChange: (state) {
          final hidden = _offScreen(state);
          if (hidden == _hidden) return;
          _hidden = hidden;
          if (hidden) {
            if (!_navigating) _stop();
          } else if (_on && _stream == null) {
            _start();
          }
        },
      );
    }
    // Never two at once: the old one could no longer be stopped.
    _stream?.cancel();
    _stream = ref
        .read(locationSourceProvider)
        .follow(accurate: _navigating, notification: _navigation)
        .listen(
          (fix) {
            state = LocationState(LocationStatus.enabled, fix);
            _report(fix);
          },
          onError: (Object error) {
            // No fix (yet): keep searching, the browser or the device retries
            // by itself.
            if (error is! PermissionDeniedException &&
                error is! LocationServiceDisabledException) {
              if (state.fix == null) {
                state = const LocationState(LocationStatus.notFound);
                _report(null);
              }
              return;
            }
            // Permission revoked along the way, or the service turned off.
            _stop();
            state = LocationState(
              error is LocationServiceDisabledException
                  ? LocationStatus.serviceOff
                  : LocationStatus.denied,
            );
            _report(null);
          },
        );
  }

  void _stop() {
    _stream?.cancel();
    _stream = null;
  }

  void _save(bool enabled) {
    final settings = ref.read(settingsProvider);
    if (settings.locationEnabled != enabled) {
      ref
          .read(settingsProvider.notifier)
          .modify(settings.copyWith(locationEnabled: enabled));
    }
  }
}

final locationProvider = NotifierProvider<LocationNotifier, LocationState>(
  LocationNotifier.new,
);
