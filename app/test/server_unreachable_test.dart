import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:homemaps/l10n/app_localizations.dart';
import 'package:homemaps/l10n/delegates.dart';
import 'package:homemaps/providers/services.dart';
import 'package:homemaps/widgets/server_unreachable.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('"Try again" asks the server again, and shows that it does', (
    tester,
  ) async {
    var attempts = 0;
    final second = Completer<Map<String, dynamic>>();
    final c = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        mapServerProvider.overrideWith((ref) {
          if (++attempts == 1) throw StateError('no answer');
          return second.future;
        }),
      ],
    );
    addTearDown(c.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(
          locale: Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: ServerUnreachable()),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('The server cannot be reached.'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);

    await tester.tap(find.text('Try again'));
    await tester.pump();
    expect(attempts, 2);
    // Under way: no second button to press meanwhile.
    expect(find.text('Try again'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    second.complete(const {});
  });
}
