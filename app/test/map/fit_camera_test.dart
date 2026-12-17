import 'dart:math';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:homemaps/map/fit_camera.dart';
import 'package:maplibre_gl/maplibre_gl.dart';

/// Where [point] ends up in a view of [view] with this [camera] (north up,
/// flat), for a map that puts its target in the middle of what [insets] leave.
Offset onScreen(
  LatLng point,
  CameraPosition camera,
  Size view, [
  EdgeInsets insets = EdgeInsets.zero,
]) {
  Offset world(LatLng p) {
    final sine = sin(p.latitude * pi / 180);
    return Offset(
          (p.longitude + 180) / 360,
          0.5 - log((1 + sine) / (1 - sine)) / (4 * pi),
        ) *
        (512.0 * pow(2, camera.zoom));
  }

  return insets.deflateRect(Offset.zero & view).center +
      world(point) -
      world(camera.target);
}

void main() {
  const view = Size(400, 800);
  const utrecht = LatLng(52.09, 5.12), zwolle = LatLng(52.51, 6.09);

  test('the points fill the part that has to stay clear', () {
    const clear = EdgeInsets.fromLTRB(40, 60, 72, 300);
    final camera = fitCamera(
      points: [utrecht, zwolle],
      view: view,
      clear: clear,
    )!;
    final a = onScreen(utrecht, camera, view);
    final b = onScreen(zwolle, camera, view);
    final free = clear.deflateRect(Offset.zero & view);
    final shown = Rect.fromPoints(a, b);
    expect(shown.center.dx, closeTo(free.center.dx, 0.01));
    expect(shown.center.dy, closeTo(free.center.dy, 0.01));
    // One of the two directions fits exactly, the other has room to spare.
    expect(shown.width, lessThanOrEqualTo(free.width + 0.01));
    expect(shown.height, lessThanOrEqualTo(free.height + 0.01));
    expect(
      max(shown.width / free.width, shown.height / free.height),
      closeTo(1, 0.001),
    );
    expect(camera.bearing, 0);
    expect(camera.tilt, 0);
  });

  test('the same view with the insets of navigation', () {
    const clear = EdgeInsets.fromLTRB(48, 190, 48, 170);
    final insets = navigationInsets(view);
    final plain = fitCamera(
      points: [utrecht, zwolle],
      view: view,
      clear: clear,
    )!;
    final navigating = fitCamera(
      points: [utrecht, zwolle],
      view: view,
      clear: clear,
      insets: insets,
    )!;
    expect(navigating.zoom, plain.zoom);
    for (final point in [utrecht, zwolle]) {
      final without = onScreen(point, plain, view);
      final with_ = onScreen(point, navigating, view, insets);
      expect(with_.dx, closeTo(without.dx, 0.01));
      expect(with_.dy, closeTo(without.dy, 0.01));
    }
  });

  test('one point, or the same one twice: no further in than maxZoom', () {
    final camera = fitCamera(
      points: [utrecht, utrecht],
      view: view,
      clear: EdgeInsets.zero,
    )!;
    expect(camera.zoom, 18);
    expect(camera.target.latitude, closeTo(utrecht.latitude, 1e-9));
    expect(camera.target.longitude, closeTo(utrecht.longitude, 1e-9));
  });

  test('nothing to show', () {
    expect(
      fitCamera(points: const [], view: view, clear: EdgeInsets.zero),
      isNull,
    );
    expect(
      fitCamera(
        points: [utrecht, zwolle],
        view: Size.zero,
        clear: EdgeInsets.zero,
      ),
      isNull,
    );
  });

  // Known values, not worked out with the same sums as the code: at zoom 0 the
  // world is 512 wide, and twice that with every zoom level.
  test('half the world from west to east is zoom 1 in 512 pixels', () {
    for (final (width, zoom) in [(256.0, 0.0), (512.0, 1.0), (2048.0, 3.0)]) {
      final camera = fitCamera(
        points: const [LatLng(0, -90), LatLng(0, 90)],
        view: Size(width, 800),
        clear: EdgeInsets.zero,
      )!;
      expect(camera.zoom, closeTo(zoom, 1e-9));
      expect(camera.target.latitude, closeTo(0, 1e-9));
      expect(camera.target.longitude, closeTo(0, 1e-9));
    }
  });

  test('half the world from north to south is zoom 1 in 512 pixels', () {
    // The edge between the tiles of zoom 2: a quarter of the world from the
    // equator.
    const edge = 66.51326044311186;
    final camera = fitCamera(
      points: const [LatLng(edge, 5), LatLng(-edge, 5)],
      view: const Size(4000, 512),
      clear: EdgeInsets.zero,
    )!;
    expect(camera.zoom, closeTo(1, 1e-9));
    expect(camera.target.latitude, closeTo(0, 1e-9));
    expect(camera.target.longitude, closeTo(5, 1e-9));
  });

  test('a view too small for what has to stay clear', () {
    const small = Size(400, 300);
    // Together wider than the view: a quarter of it is left, and the sides
    // shrink in proportion.
    const clear = EdgeInsets.fromLTRB(420, 32, 48, 32);
    final camera = fitCamera(
      points: [utrecht, zwolle],
      view: small,
      clear: clear,
    )!;
    final shown = Rect.fromPoints(
      onScreen(utrecht, camera, small),
      onScreen(zwolle, camera, small),
    );
    expect(shown.left, greaterThanOrEqualTo(420 * 300 / 468 - 0.01));
    expect(shown.right, lessThanOrEqualTo(400 - 48 * 300 / 468 + 0.01));
    expect(shown.center.dx, closeTo(420 * 300 / 468 + 50, 0.01));
    expect(shown.center.dy, closeTo(150, 0.01));
  });
}
