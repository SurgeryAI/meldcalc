import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

import '../services/mmat_data_service.dart';

/// Nearest-location rendering of the MMaT heatmap.
///
/// Every point within 150 NM of at least one donor-hospital location takes the
/// color band of the *nearest* location (great-circle distance); points
/// farther than 150 NM from every location stay clear. Coverage is therefore
/// identical to the union of the 150 NM circles, but unlike stacked
/// translucent circles the result does not depend on draw order: each colored
/// point shows exactly one location's published band, so cohorts can be
/// compared directly.
///
/// The surface is rasterized off the UI thread (see [rasterizeNearestLocations])
/// on a grid whose rows are evenly spaced in Web Mercator, so drawing it with
/// a straight scale between its corner coordinates is exact on the map.
class MmatNearestLocationLayer extends StatefulWidget {
  const MmatNearestLocationLayer({
    super.key,
    required this.transitionKey,
    required this.groups,
    required this.colorForScore,
    this.opacity = 0.5,
  });

  /// Identifies what [groups] represents (data source + cohort + filter). A
  /// new key, not a new list instance, triggers re-rasterization.
  final String transitionKey;
  final List<MmatLocationGroup> groups;

  /// Band color for a representative score (the app's fixed MMaT scale).
  final Color Function(int score) colorForScore;

  /// Opacity of the surface over the basemap.
  final double opacity;

  @override
  State<MmatNearestLocationLayer> createState() =>
      _MmatNearestLocationLayerState();
}

class _MmatNearestLocationLayerState extends State<MmatNearestLocationLayer>
    with SingleTickerProviderStateMixin {
  List<_GpuRaster> _current = const [];
  List<_GpuRaster> _previous = const [];
  int _generation = 0;

  late final AnimationController _fade = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 280),
    value: 1,
  )..addStatusListener((status) {
      if (status == AnimationStatus.completed && _previous.isNotEmpty) {
        final old = _previous;
        setState(() => _previous = const []);
        _dispose(old);
      }
    });

  @override
  void initState() {
    super.initState();
    _rebuild();
  }

  @override
  void didUpdateWidget(covariant MmatNearestLocationLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.transitionKey != widget.transitionKey) _rebuild();
  }

  Future<void> _rebuild() async {
    final generation = ++_generation;
    final groups = widget.groups;
    final n = groups.length;
    final lats = Float64List(n);
    final lons = Float64List(n);
    final colors = Uint32List(n);
    for (var i = 0; i < n; i++) {
      final g = groups[i];
      lats[i] = g.latitude;
      lons[i] = g.longitude;
      colors[i] = widget.colorForScore(g.representativeScore).toARGB32();
    }
    final rasters = await compute(
      rasterizeNearestLocations,
      NearestLocationRequest(lats, lons, colors),
    );
    if (!mounted || generation != _generation) return;
    final images = <_GpuRaster>[];
    for (final r in rasters) {
      images.add(_GpuRaster(r, await _toImage(r.rgba, r.width, r.height)));
    }
    if (!mounted || generation != _generation) {
      _dispose(images);
      return;
    }
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    setState(() {
      // A transition interrupted mid-fade drops the oldest surface.
      _dispose(_previous);
      _previous = reduceMotion ? const [] : _current;
      if (reduceMotion) _dispose(_current);
      _current = images;
    });
    if (_previous.isEmpty) {
      _fade.value = 1;
    } else {
      _fade.forward(from: 0);
    }
  }

  static Future<ui.Image> _toImage(Uint8List rgba, int width, int height) {
    final done = Completer<ui.Image>();
    ui.decodeImageFromPixels(
        rgba, width, height, ui.PixelFormat.rgba8888, done.complete);
    return done.future;
  }

  static void _dispose(List<_GpuRaster> rasters) {
    for (final r in rasters) {
      r.image.dispose();
    }
  }

  @override
  void dispose() {
    _generation++;
    _fade.dispose();
    _dispose(_current);
    _dispose(_previous);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final camera = MapCamera.of(context);
    return MobileLayerTransformer(
      child: RepaintBoundary(
        child: AnimatedBuilder(
          animation: _fade,
          builder: (context, child) => CustomPaint(
            painter: _NearestLocationPainter(
              camera: camera,
              current: _current,
              previous: _previous,
              opacity: widget.opacity,
              t: _previous.isEmpty ? 1 : _fade.value,
            ),
            size: camera.size,
            isComplex: true,
          ),
        ),
      ),
    );
  }
}

class _GpuRaster {
  _GpuRaster(this.bounds, this.image);
  final NearestLocationRaster bounds;
  final ui.Image image;
}

class _NearestLocationPainter extends CustomPainter {
  _NearestLocationPainter({
    required this.camera,
    required this.current,
    required this.previous,
    required this.opacity,
    required this.t,
  });

  final MapCamera camera;
  final List<_GpuRaster> current;
  final List<_GpuRaster> previous;
  final double opacity;
  final double t;

  void _draw(Canvas canvas, List<_GpuRaster> rasters, double alpha) {
    if (alpha <= 0) return;
    final paint = Paint()
      ..filterQuality = FilterQuality.low
      ..color = Color.fromRGBO(0, 0, 0, alpha.clamp(0.0, 1.0));
    for (final r in rasters) {
      final b = r.bounds;
      final nw = camera.getOffsetFromOrigin(LatLng(b.north, b.west));
      final se = camera.getOffsetFromOrigin(LatLng(b.south, b.east));
      canvas.drawImageRect(
        r.image,
        Rect.fromLTWH(0, 0, b.width.toDouble(), b.height.toDouble()),
        Rect.fromPoints(nw, se),
        paint,
      );
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    canvas.clipRect(Offset.zero & size);
    _draw(canvas, previous, opacity * (1 - t));
    _draw(canvas, current, opacity * t);
  }

  @override
  bool shouldRepaint(_NearestLocationPainter old) =>
      old.camera != camera ||
      !identical(old.current, current) ||
      !identical(old.previous, previous) ||
      old.opacity != opacity ||
      old.t != t;
}

// ── Rasterization (runs in a background isolate) ─────────────────────────────

/// Input for [rasterizeNearestLocations]: one entry per map location.
@immutable
class NearestLocationRequest {
  const NearestLocationRequest(this.latitudes, this.longitudes, this.argb);
  final Float64List latitudes;
  final Float64List longitudes;

  /// Opaque band color per location, 0xAARRGGBB.
  final Uint32List argb;
}

/// One rasterized region. Rows are evenly spaced in Web Mercator y, columns
/// evenly spaced in longitude, so the image maps linearly onto the map
/// between its corners.
@immutable
class NearestLocationRaster {
  const NearestLocationRaster({
    required this.west,
    required this.east,
    required this.north,
    required this.south,
    required this.width,
    required this.height,
    required this.rgba,
    required this.nearest,
  });
  final double west, east, north, south;
  final int width, height;

  /// Straight (non-premultiplied) RGBA, alpha 255 where covered, else 0.
  final Uint8List rgba;

  /// Index into the request's locations of each pixel's nearest location,
  /// or -1 where no location is within 150 NM. Row-major, top row first.
  final Int32List nearest;
}

/// Angular radius of the 150 NM MMaT circle: 1 NM is one arc-minute.
const double _radiusDeg = 150 / 60;

/// Grid spacing in degrees of longitude (~4.5 km at 35°N).
const double _stepDeg = 0.05;

double _mercY(double latDeg) {
  final phi = latDeg * math.pi / 180;
  return math.log(math.tan(math.pi / 4 + phi / 2));
}

double _latOfMercY(double y) =>
    (2 * math.atan(math.exp(y)) - math.pi / 2) * 180 / math.pi;

/// Splits locations into separate rasters so the oceans between Alaska,
/// Hawaii, Puerto Rico and the lower 48 are not rasterized.
int _regionOf(double lat, double lon) {
  if (lat > 50 && lon < -129) return 1; // Alaska
  if (lon < -150) return 2; // Hawaii and Pacific
  if (lat < 20 && lon > -70) return 3; // Puerto Rico / Caribbean
  return 0; // Lower 48, Bahamas, Bermuda
}

/// Nearest-location surface for every region that has locations.
///
/// Each location "stamps" the pixels within 2.5° of arc (150 NM), keeping per
/// pixel the location with the largest dot product of unit vectors, i.e. the
/// smallest great-circle distance.
List<NearestLocationRaster> rasterizeNearestLocations(NearestLocationRequest req) {
  final byRegion = <int, List<int>>{};
  for (var i = 0; i < req.latitudes.length; i++) {
    (byRegion[_regionOf(req.latitudes[i], req.longitudes[i])] ??= <int>[]).add(i);
  }
  final cosRadius = math.cos(_radiusDeg * math.pi / 180);
  final out = <NearestLocationRaster>[];

  for (final idx in byRegion.values) {
    var minLat = 90.0, maxLat = -90.0, minLon = 180.0, maxLon = -180.0;
    for (final i in idx) {
      minLat = math.min(minLat, req.latitudes[i]);
      maxLat = math.max(maxLat, req.latitudes[i]);
      minLon = math.min(minLon, req.longitudes[i]);
      maxLon = math.max(maxLon, req.longitudes[i]);
    }
    final south = math.max(-84.0, minLat - _radiusDeg);
    final north = math.min(84.0, maxLat + _radiusDeg);
    final poleward = math.max(north.abs(), south.abs());
    final lonPad = _radiusDeg / math.cos(poleward * math.pi / 180);
    final west = math.max(-180.0, minLon - lonPad);
    final east = math.min(180.0, maxLon + lonPad);

    final width = ((east - west) / _stepDeg).ceil();
    final yTop = _mercY(north), yBottom = _mercY(south);
    final dy = _stepDeg * math.pi / 180;
    final height = ((yTop - yBottom) / dy).ceil();
    final effEast = west + width * _stepDeg;
    final effSouth = _latOfMercY(yTop - height * dy);

    final rowSin = Float64List(height), rowCos = Float64List(height);
    for (var r = 0; r < height; r++) {
      final lat = _latOfMercY(yTop - (r + 0.5) * dy) * math.pi / 180;
      rowSin[r] = math.sin(lat);
      rowCos[r] = math.cos(lat);
    }
    final colSin = Float64List(width), colCos = Float64List(width);
    for (var c = 0; c < width; c++) {
      final lon = (west + (c + 0.5) * _stepDeg) * math.pi / 180;
      colSin[c] = math.sin(lon);
      colCos[c] = math.cos(lon);
    }

    final best = Float64List(width * height)..fillRange(0, width * height, cosRadius);
    final nearest = Int32List(width * height)..fillRange(0, width * height, -1);

    for (final i in idx) {
      final lat = req.latitudes[i], lon = req.longitudes[i];
      final phi = lat * math.pi / 180, lam = lon * math.pi / 180;
      final sPhi = math.sin(phi), cPhi = math.cos(phi);
      final sLam = math.sin(lam), cLam = math.cos(lam);

      final rTop = ((yTop - _mercY(math.min(84.0, lat + _radiusDeg))) / dy).floor();
      final rBot = ((yTop - _mercY(math.max(-84.0, lat - _radiusDeg))) / dy).ceil();
      final edge = math.min(89.0, lat.abs() + _radiusDeg) * math.pi / 180;
      final span = _radiusDeg / math.cos(edge);
      final cLeft = ((lon - span - west) / _stepDeg).floor();
      final cRight = ((lon + span - west) / _stepDeg).ceil();
      final r0 = math.max(0, rTop), r1 = math.min(height - 1, rBot);
      final c0 = math.max(0, cLeft), c1 = math.min(width - 1, cRight);

      for (var r = r0; r <= r1; r++) {
        final a = rowSin[r] * sPhi;
        final b = rowCos[r] * cPhi;
        final base = r * width;
        for (var c = c0; c <= c1; c++) {
          final d = a + b * (colCos[c] * cLam + colSin[c] * sLam);
          final k = base + c;
          if (d > best[k]) {
            best[k] = d;
            nearest[k] = i;
          }
        }
      }
    }

    final rgba = Uint8List(width * height * 4);
    for (var k = 0; k < nearest.length; k++) {
      final i = nearest[k];
      if (i < 0) continue;
      final argb = req.argb[i];
      final o = k * 4;
      rgba[o] = (argb >> 16) & 0xFF;
      rgba[o + 1] = (argb >> 8) & 0xFF;
      rgba[o + 2] = argb & 0xFF;
      rgba[o + 3] = 0xFF;
    }
    out.add(NearestLocationRaster(
      west: west,
      east: effEast,
      north: north,
      south: effSouth,
      width: width,
      height: height,
      rgba: rgba,
      nearest: nearest,
    ));
  }
  return out;
}
