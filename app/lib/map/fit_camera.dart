import 'dart:math';

import 'package:flutter/widgets.dart';
import 'package:maplibre_gl/maplibre_gl.dart';

/// What the camera keeps clear by itself during navigation: your location, the
/// target of the camera, then sits at about two thirds of the height, so you
/// see what lies ahead of you.
EdgeInsets navigationInsets(Size view) =>
    EdgeInsets.only(top: view.height * 0.35);

/// The camera, north up and flat, that shows all of [points] in the part of
/// [view] that [clear] leaves free.
///
/// Worked out here instead of with `CameraUpdate.newLatLngBounds`: on Android
/// that one's padding stays behind as the padding of the camera, and from then
/// on every "go to this point" ends up in the middle of that padded area
/// instead of where the app wants it. This one leaves the padding alone and
/// allows for the [insets] the camera already has (see [navigationInsets]).
CameraPosition? fitCamera({
  required Iterable<LatLng> points,
  required Size view,
  required EdgeInsets clear,
  EdgeInsets insets = EdgeInsets.zero,
  double maxZoom = 18,
}) {
  if (points.isEmpty || view.isEmpty) return null;
  var left = double.infinity, right = double.negativeInfinity;
  var top = double.infinity, bottom = double.negativeInfinity;
  for (final p in points) {
    final x = _x(p.longitude), y = _y(p.latitude);
    left = min(left, x);
    right = max(right, x);
    top = min(top, y);
    bottom = max(bottom, y);
  }
  // A view too small for what has to stay clear: keep less clear, each side
  // in proportion.
  final shrinkX = _shrink(clear.horizontal, view.width);
  final shrinkY = _shrink(clear.vertical, view.height);
  final left_ = clear.left * shrinkX, top_ = clear.top * shrinkY;
  final width = view.width - clear.horizontal * shrinkX;
  final height = view.height - clear.vertical * shrinkY;
  final spanX = right - left, spanY = bottom - top;
  final scale = min(
    spanX > 0 ? width / spanX : double.infinity,
    spanY > 0 ? height / spanY : double.infinity,
  );
  final zoom = scale.isFinite
      ? (log(scale / _tile) / ln2).clamp(0.0, maxZoom)
      : maxZoom;
  // The middle of the points has to come to the middle of the free part; the
  // camera puts its target in the middle of what its own insets leave.
  final wanted = Offset(left_ + width / 2, top_ + height / 2);
  final target = insets.deflateRect(Offset.zero & view).center;
  final world = _tile * pow(2, zoom);
  final shift = (target - wanted) / world.toDouble();
  return CameraPosition(
    target: LatLng(
      _latitude((top + bottom) / 2 + shift.dy),
      _longitude((left + right) / 2 + shift.dx),
    ),
    zoom: zoom,
  );
}

/// By how much [clear], the two sides of one direction together, has to
/// shrink so that at least a quarter of [size] is left for the points.
double _shrink(double clear, double size) =>
    clear > size * 0.75 ? size * 0.75 / clear : 1;

/// The size of the world at zoom 0, in logical pixels.
const _tile = 512.0;

// Web Mercator, the world as a square from 0 to 1, north at the top.
double _x(double longitude) => (longitude + 180) / 360;
double _y(double latitude) {
  final sine = sin(latitude.clamp(-85.0, 85.0) * pi / 180);
  return 0.5 - log((1 + sine) / (1 - sine)) / (4 * pi);
}

double _longitude(double x) => x * 360 - 180;
double _latitude(double y) =>
    (2 * atan(exp((0.5 - y) * 2 * pi)) - pi / 2) * 180 / pi;
