import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:homemaps/l10n/app_localizations.dart';
import 'package:homemaps/l10n/delegates.dart';
import 'package:homemaps/providers/location.dart';
import 'package:homemaps/providers/settings.dart';
import 'package:homemaps/widgets/map_buttons.dart';
import 'package:material_ui/material_ui.dart';

import 'helpers/fake_source.dart';

void main() {
  late ProviderContainer c;
  var myLocation = 0, northUp = 0;

  Future<void> show(WidgetTester tester) async {
    myLocation = northUp = 0;
    c = ProviderContainer(
      overrides: [
        locationSourceProvider.overrideWithBuild(
          (_, _) => FakeSource(PermissionAnswer.yes),
        ),
      ],
    );
    addTearDown(c.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: MapButtons(
              onMyLocation: () => myLocation++,
              onNorthUp: () => northUp++,
            ),
          ),
        ),
      ),
    );
  }

  Future<void> choose(WidgetTester tester, String text) async {
    await tester.tap(find.byTooltip('Layers'));
    await tester.pumpAndSettle();
    // The text sits in an interceptor (for the web) that takes no pointer
    // itself; the menu item around it gets the tap.
    await tester.tap(find.text(text).last, warnIfMissed: false);
    await tester.pumpAndSettle();
  }

  testWidgets('the layers menu turns traffic and cameras on and off', (
    tester,
  ) async {
    await show(tester);
    final before = c.read(settingsProvider);
    await choose(tester, 'Traffic');
    expect(c.read(settingsProvider).trafficOnMap, !before.trafficOnMap);
    expect(c.read(settingsProvider).speedCameras, before.speedCameras);
    await choose(tester, 'Traffic');
    expect(c.read(settingsProvider).trafficOnMap, before.trafficOnMap);
    // Day and night belong to the Map style: with another one they go.
    expect(c.read(settingsProvider).style, MapStyle.map.id);
    await choose(tester, MapTheme.night.label(await _english()));
    expect(c.read(settingsProvider).theme, MapTheme.night);
    await choose(tester, MapStyle.light.label(await _english()));
    expect(c.read(settingsProvider).style, MapStyle.light.id);
    await tester.tap(find.byTooltip('Layers'));
    await tester.pumpAndSettle();
    expect(find.text(MapTheme.night.label(await _english())), findsNothing);
  });

  testWidgets('"My location" in the menu goes the way of the button', (
    tester,
  ) async {
    await show(tester);
    // The location is off: turning it on is the screen's, it moves the map.
    await choose(tester, 'My location');
    expect(myLocation, 1);
    await tester.tap(find.byTooltip('My location'));
    expect(myLocation, 2);
    await tester.tap(find.byTooltip('North up'));
    expect(northUp, 1);
  });
}

Future<AppLocalizations> _english() =>
    AppLocalizations.delegate.load(const Locale('en'));
