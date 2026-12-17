import 'dart:ui';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:homemaps/providers/settings.dart';
import 'package:geolocator/geolocator.dart';
import 'package:homemaps/providers/location.dart';

import 'helpers/fake_source.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  ProviderContainer container(FakeSource source) {
    final c = ProviderContainer(
      overrides: [locationSourceProvider.overrideWithBuild((_, _) => source)],
    );
    addTearDown(c.dispose);
    return c;
  }

  test(
    'permission: waits for the first fix and remembers that it is on',
    () async {
      final source = FakeSource(PermissionAnswer.yes);
      final c = container(source);
      final wait = c.read(locationProvider.notifier).turnOn();
      await Future<void>.delayed(Duration.zero);
      expect(c.read(locationProvider).status, LocationStatus.searching);
      source.fixes.add(fix(52.1));
      expect((await wait)?.point.latitude, 52.1);
      expect(c.read(locationProvider).status, LocationStatus.enabled);
      expect(c.read(settingsProvider).locationEnabled, isTrue);
      // A second tap doesn't ask again.
      await c.read(locationProvider.notifier).turnOn();
      expect(source.requested, 1);
    },
  );

  test('denied and never: no fix, and the reason in the state', () async {
    final source = FakeSource(PermissionAnswer.no);
    final c = container(source);
    expect(await c.read(locationProvider.notifier).turnOn(), isNull);
    expect(c.read(locationProvider).status, LocationStatus.denied);
    source.response = PermissionAnswer.never;
    expect(await c.read(locationProvider.notifier).turnOn(), isNull);
    expect(c.read(locationProvider).status, LocationStatus.permanentlyDenied);
    expect(c.read(settingsProvider).locationEnabled, isFalse);
  });

  test('turning off clears the fix and the setting', () async {
    final source = FakeSource(PermissionAnswer.yes);
    final c = container(source);
    final wait = c.read(locationProvider.notifier).turnOn();
    await Future<void>.delayed(Duration.zero);
    source.fixes.add(fix(52.1));
    await wait;
    c.read(locationProvider.notifier).turnOff();
    expect(c.read(locationProvider).fix, isNull);
    expect(c.read(settingsProvider).locationEnabled, isFalse);
  });

  test(
    'navigation restarts the stream, accurate and with a notification',
    () async {
      final source = FakeSource(PermissionAnswer.yes);
      final c = container(source);
      final wait = c.read(locationProvider.notifier).turnOn();
      await Future<void>.delayed(Duration.zero);
      source.fixes.add(fix(52.1));
      await wait;
      expect(source.lastAccurate, isFalse);
      c.read(locationProvider.notifier).navigation((
        title: 'Navigation',
        text: 'x',
      ));
      expect(source.lastAccurate, isTrue);
      expect(source.lastNotification?.title, 'Navigation');
    },
  );

  test(
    'no position fix: "not found", keep searching, and later simply on',
    () async {
      final source = FakeSource(PermissionAnswer.yes);
      final c = container(source);
      final wait = c.read(locationProvider.notifier).turnOn();
      await Future<void>.delayed(Duration.zero);
      source.fixes.addError(const PositionUpdateException('indoors'));
      expect(await wait, isNull);
      expect(c.read(locationProvider).status, LocationStatus.notFound);
      // The stream is still running: a fix simply turns it on.
      source.fixes.add(fix(52.1));
      await Future<void>.delayed(Duration.zero);
      expect(c.read(locationProvider).status, LocationStatus.enabled);
    },
  );

  test('permission revoked en route: denied, and the stream stops', () async {
    final source = FakeSource(PermissionAnswer.yes);
    final c = container(source);
    final wait = c.read(locationProvider.notifier).turnOn();
    await Future<void>.delayed(Duration.zero);
    source.fixes.add(fix(52.1));
    await wait;
    source.fixes.addError(const PermissionDeniedException('gone'));
    await Future<void>.delayed(Duration.zero);
    expect(c.read(locationProvider).status, LocationStatus.denied);
    expect(source.fixes.hasListener, isFalse);
  });

  test('a second tap while permission is being asked: one stream', () async {
    final source = FakeSource(PermissionAnswer.yes);
    final c = container(source);
    final notifier = c.read(locationProvider.notifier);
    final first = notifier.turnOn();
    final second = notifier.turnOn();
    await Future<void>.delayed(Duration.zero);
    expect(source.requested, 1);
    expect(source.follows, 1);
    source.fixes.add(fix(52.1));
    expect((await first)?.point.latitude, 52.1);
    expect((await second)?.point.latitude, 52.1);
    // And off is off: no forgotten stream that turns it back on.
    notifier.turnOff();
    source.fixes.add(fix(52.2));
    await Future<void>.delayed(Duration.zero);
    expect(c.read(locationProvider).status, LocationStatus.off);
  });

  test('navigation started while the app is off screen gets fixes', () async {
    final source = FakeSource(PermissionAnswer.yes);
    final c = container(source);
    final notifier = c.read(locationProvider.notifier);
    final wait = notifier.turnOn();
    await Future<void>.delayed(Duration.zero);
    source.fixes.add(fix(52.1));
    await wait;

    // The phone is locked: the stream stops, the last fix stays.
    final binding = TestWidgetsFlutterBinding.instance;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    addTearDown(
      () => binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed),
    );
    source.fixes.add(fix(52.2));
    await Future<void>.delayed(Duration.zero);
    expect(c.read(locationProvider).fix?.point.latitude, 52.1);

    // The car starts navigating.
    notifier.navigation((title: 'To Ede', text: 'x'));
    source.fixes.add(fix(52.3));
    await Future<void>.delayed(Duration.zero);
    expect(c.read(locationProvider).fix?.point.latitude, 52.3);
    expect(source.lastAccurate, isTrue);

    // Done, still off screen: nothing keeps the GPS on.
    notifier.navigation(null);
    source.fixes.add(fix(52.4));
    await Future<void>.delayed(Duration.zero);
    expect(c.read(locationProvider).fix?.point.latitude, 52.3);
  });

  test('started by the car, no window: one fix and the GPS rests', () async {
    // An engine without the phone's activity: no window from the start, and
    // so never a "hidden" to stop the stream on.
    final binding = TestWidgetsFlutterBinding.instance;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.detached);
    addTearDown(
      () => binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed),
    );
    final source = FakeSource(PermissionAnswer.yes);
    final c = container(source);
    final notifier = c.read(locationProvider.notifier);

    // The car asks where you are, for a route.
    final wait = notifier.turnOn();
    await Future<void>.delayed(Duration.zero);
    expect(source.fixes.hasListener, isTrue);
    source.fixes.add(fix(52.1));
    expect((await wait)?.point.latitude, 52.1);
    expect(source.fixes.hasListener, isFalse);

    // The next question gets a fresh fix, not the old one.
    final again = notifier.turnOn();
    await Future<void>.delayed(Duration.zero);
    source.fixes.add(fix(52.2));
    expect((await again)?.point.latitude, 52.2);
    expect(source.fixes.hasListener, isFalse);

    // Navigating needs the stream, also without a window.
    notifier.navigation((title: 'To Ede', text: 'x'));
    expect(source.fixes.hasListener, isTrue);
    notifier.navigation(null);
    expect(source.fixes.hasListener, isFalse);

    // The phone's app is opened: the location is on, so it follows again.
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(source.fixes.hasListener, isTrue);
  });
}
