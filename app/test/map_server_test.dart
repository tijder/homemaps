import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:homemaps/models/app_config.dart';
import 'package:homemaps/providers/services.dart';

/// A server that isn't there: no answer, until the request is cancelled.
class _Silent implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    await cancelFuture;
    throw DioException.requestCancelled(requestOptions: options, reason: null);
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  // testWidgets for its clock: the five seconds pass without waiting.
  testWidgets('a server that does not answer: the map opens on the fallback '
      'after five seconds', (tester) async {
    final c = ProviderContainer(
      overrides: [
        appConfigProvider.overrideWithValue(
          AppConfig.fromServer('http://fake'),
        ),
        dioProvider.overrideWithValue(Dio()..httpClientAdapter = _Silent()),
      ],
    );
    addTearDown(c.dispose);
    c.listen(mapStartProvider, (_, _) {});
    await tester.pump(mapServerTimeout - const Duration(milliseconds: 100));
    expect(c.read(mapStartProvider).hasValue, isFalse);
    await tester.pump(const Duration(milliseconds: 200));
    expect(c.read(mapServerProvider).hasError, isTrue);
    expect(c.read(mapStartProvider).value?.target.latitude, 52.2);
    c.dispose();
  });
}
