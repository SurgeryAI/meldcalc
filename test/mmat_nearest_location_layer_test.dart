import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meldcalc/views/mmat_heatmap_view.dart';
import 'package:meldcalc/views/mmat_nearest_location_layer.dart';

double _mercY(double latDeg) =>
    math.log(math.tan(math.pi / 4 + latDeg * math.pi / 180 / 2));

/// Location index at ([lat], [lon]) in [r], or -1 when uncovered.
int _nearestAt(NearestLocationRaster r, double lat, double lon) {
  final col = ((lon - r.west) / (r.east - r.west) * r.width).floor();
  final row = ((_mercY(r.north) - _mercY(lat)) /
          (_mercY(r.north) - _mercY(r.south)) *
          r.height)
      .floor();
  if (col < 0 || col >= r.width || row < 0 || row >= r.height) return -1;
  return r.nearest[row * r.width + col];
}

void main() {
  test('scoreBand orders the color bands lowest to highest', () {
    expect(
      [25, 29, 30, 31, 32, 33, 34, 40].map(MmatHeatmapView.scoreBand).toList(),
      [0, 0, 1, 2, 3, 3, 4, 4],
    );
  });

  group('rasterizeNearestLocations', () {
    // Two locations 4° of longitude apart on the 40th parallel.
    final rasters = rasterizeNearestLocations(NearestLocationRequest(
      Float64List.fromList([40, 40]),
      Float64List.fromList([-100, -96]),
      Uint32List.fromList([0xFF1976D2, 0xFFC62828]),
    ));

    test('produces one raster for one region', () {
      expect(rasters, hasLength(1));
    });

    test('each covered pixel takes the nearest location', () {
      final r = rasters.single;
      expect(_nearestAt(r, 40, -99), 0);
      expect(_nearestAt(r, 40, -98.3), 0);
      expect(_nearestAt(r, 40, -97.7), 1);
      expect(_nearestAt(r, 40, -95), 1);
      expect(_nearestAt(r, 42, -100), 0);
    });

    test('pixels beyond 150 NM of every location stay clear', () {
      final r = rasters.single;
      // 3° of latitude = 180 NM north of the first location.
      expect(_nearestAt(r, 43, -100), -1);
      // 3.5° of longitude at 40°N ≈ 2.7° of arc ≈ 161 NM west of it.
      expect(_nearestAt(r, 40, -103.5), -1);
    });

    test('colors are opaque where covered and transparent elsewhere', () {
      final r = rasters.single;
      var covered = 0;
      for (var k = 0; k < r.nearest.length; k++) {
        final alpha = r.rgba[k * 4 + 3];
        if (r.nearest[k] >= 0) {
          covered++;
          expect(alpha, 0xFF);
        } else {
          expect(alpha, 0);
        }
      }
      expect(covered, greaterThan(0));
    });
  });
}
