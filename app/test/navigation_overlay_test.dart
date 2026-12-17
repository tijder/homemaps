import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:homemaps/l10n/app_localizations.dart';
import 'package:homemaps/l10n/delegates.dart';
import 'package:homemaps/models/place.dart';
import 'package:homemaps/navigation/navigation_provider.dart';
import 'package:homemaps/navigation/route_tracker.dart';
import 'package:homemaps/widgets/navigation_overlay.dart';
import 'package:material_ui/material_ui.dart';

import 'navigation_test.dart' show fix, stroe;

void main() {
  final route = stroe();
  final nav = NavigationState(
    route: route,
    destinations: [Place(label: 'Voorthuizen', point: route.points.last)],
    status: RouteTracker(route).track(fix(route.points[3])),
  );

  testWidgets('"Re-centre" only while looking around, and stop is passed on', (
    tester,
  ) async {
    final followed = <bool>[];
    var stopped = 0;
    Widget overlay({required bool following}) => ProviderScope(
      child: MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: NavigationOverlay(
            nav,
            wide: false,
            following: following,
            onFollowing: followed.add,
            onStopped: () => stopped++,
            fit: () => null,
          ),
        ),
      ),
    );
    await tester.pumpWidget(overlay(following: true));
    expect(find.text('Re-centre'), findsNothing);

    await tester.pumpWidget(overlay(following: false));
    await tester.tap(find.text('Re-centre'));
    expect(followed, [true]);

    await tester.tap(find.text('Stop'));
    expect(stopped, 1);
  });

  testWidgets('the overview without a map changes nothing', (tester) async {
    final followed = <bool>[];
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: NavigationOverlay(
              nav,
              wide: false,
              following: true,
              onFollowing: followed.add,
              onStopped: () {},
              fit: () => null,
            ),
          ),
        ),
      ),
    );
    // Not navigating as far as the provider knows: "More" has nothing to show.
    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
    expect(followed, isEmpty);
  });
}
