import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:homemaps/l10n/app_localizations.dart';
import 'package:homemaps/l10n/delegates.dart';
import 'package:homemaps/models/profile.dart';
import 'package:homemaps/providers/services.dart';
import 'package:homemaps/services/along_route.dart';
import 'package:homemaps/widgets/along_route_search.dart';
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:material_ui/material_ui.dart';

/// A search that never answers; remembers the token of each.
class _SlowSearch extends AlongRouteService {
  _SlowSearch() : super(Dio(), 'http://fake/tiles', 'http://fake/valhalla');

  final tokens = <CancelToken>[];

  @override
  Future<List<AlongRouteHit>> search(
    List<LatLng> line,
    PoiCategory category, {
    required Profile profile,
    required String unnamedLabel,
    double maxDistance = 1000,
    double maxLength = 80000,
    int maxCandidates = 20,
    CancelToken? cancel,
  }) {
    tokens.add(cancel!);
    return Completer<List<AlongRouteHit>>().future;
  }
}

void main() {
  testWidgets('another category or closing the sheet cancels the search that '
      'was under way', (tester) async {
    final service = _SlowSearch();
    Widget app(Widget child) => ProviderScope(
      overrides: [alongRouteProvider.overrideWithValue(service)],
      child: MaterialApp(
        locale: const Locale('nl'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: child),
      ),
    );
    await tester.pumpWidget(
      app(
        AlongRouteSearch(
          line: const [LatLng(52.08, 5.58), LatLng(52.08, 5.61)],
          onChosen: (_) {},
        ),
      ),
    );
    await tester.tap(find.text('Tanken'));
    await tester.pump();
    expect(service.tokens.single.isCancelled, isFalse);

    await tester.tap(find.text('Supermarkt'));
    await tester.pump();
    expect(service.tokens, hasLength(2));
    expect(service.tokens.first.isCancelled, isTrue);
    expect(service.tokens.last.isCancelled, isFalse);

    // The sheet is closed.
    await tester.pumpWidget(app(const SizedBox()));
    expect(service.tokens.last.isCancelled, isTrue);
  });
}
