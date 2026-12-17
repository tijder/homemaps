import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:homemaps/models/profile.dart';
import 'package:homemaps/services/valhalla_service.dart';
import 'package:maplibre_gl/maplibre_gl.dart';

// Apart from valhalla_service_test.dart: that one also runs in the browser,
// where there is no file to read the answer from.

/// Answers every request with the Stroe route and remembers the paths.
class _FakeValhalla implements HttpClientAdapter {
  final paths = <String>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    paths.add(options.uri.path);
    return ResponseBody.fromString(
      File('test/fixtures/valhalla_stroe.json').readAsStringSync(),
      200,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  const a = LatLng(52.09, 5.12), b = LatLng(52.2, 5.0);

  test('the time without traffic is a second request, and only when it is '
      'asked for', () async {
    final server = _FakeValhalla();
    final service = ValhallaService(
      Dio()..httpClientAdapter = server,
      'http://fake/valhalla',
    );
    await service.route([a, b], Profile.car, language: 'nl-NL');
    expect(server.paths, ['/valhalla/route', '/valhalla/trace_route']);
    server.paths.clear();
    // En route: one request, and the new route is there.
    final routes = await service.route(
      [a, b],
      Profile.car,
      language: 'nl-NL',
      withDelay: false,
    );
    expect(server.paths, ['/valhalla/route']);
    expect(routes.single.normalSeconds, isNull);
  });
}
