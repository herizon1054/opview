// 地圖跟車的計算（不含畫面，方便測試）：車頭方向、依車速縮放、位置預估、白天 / 夜晚
import 'dart:math' as math;

const _rad = math.pi / 180;

class MapCamera {
  final double lat, lon, zoom, bearing;
  const MapCamera(this.lat, this.lon, this.zoom, this.bearing);
}

class MapFollow {
  /// 低於這個車速，GPS 的方向不可靠（停等時會亂轉）→ 維持上一個方向
  static const minHeadingSpeed = 1.5; // m/s
  /// 位置預估上限：GPS 每秒一次、鏡頭用 1 秒滑過去，不預估的話畫面會慢一秒
  static const maxLead = 40.0; // 公尺

  double _heading = 0;
  double _speed = 0;
  double? lat, lon;
  bool get hasFix => lat != null;
  /// 車頭方向（度，正北 = 0）
  double get heading => _heading;

  /// speed：公尺/秒；heading：度，沒有值時是負數或 NaN
  void update({required double lat, required double lon, required double speed, required double heading}) {
    this.lat = lat;
    this.lon = lon;
    final v = speed.isFinite && speed > 0 ? speed : 0.0;
    _speed = _speed == 0 ? v : _speed * .6 + v * .4;
    if (v >= minHeadingSpeed && heading.isFinite && heading >= 0) _heading = heading % 360;
  }

  /// 車速 → 縮放：市區看得到巷弄，高速公路看遠一點
  static double zoomFor(double mps) {
    const table = [(0.0, 16.8), (30.0, 16.6), (50.0, 16.0), (80.0, 15.2), (110.0, 14.6)];
    final k = mps * 3.6;
    if (k <= table.first.$1) return table.first.$2;
    for (var i = 1; i < table.length; i++) {
      final (a, za) = table[i - 1];
      final (b, zb) = table[i];
      if (k <= b) return za + (zb - za) * (k - a) / (b - a);
    }
    return table.last.$2;
  }

  /// headingUp：車頭朝上；false = 北方朝上。zoomOffset：使用者按 ＋／－ 的調整
  MapCamera camera({required bool headingUp, double zoomOffset = 0}) {
    var la = lat ?? 23.7, lo = lon ?? 120.95;
    final d = _speed < minHeadingSpeed ? 0.0 : math.min(_speed, maxLead);
    if (d > 0) {
      la += d * math.cos(_heading * _rad) / 111320;
      lo += d * math.sin(_heading * _rad) / (111320 * math.cos(la * _rad));
    }
    return MapCamera(la, lo, (zoomFor(_speed) + zoomOffset).clamp(9.0, 18.5).toDouble(), headingUp ? _heading : 0);
  }
}

/// 太陽高度角（度，誤差約 1 度，只用來切換日夜配色）
double sunAltitude(DateTime t, double lat, double lon) {
  final n = t.toUtc().difference(DateTime.utc(2000, 1, 1, 12)).inSeconds / 86400;
  final g = (357.529 + .98560028 * n) * _rad;
  final l = (280.459 + .98564736 * n + 1.915 * math.sin(g) + .02 * math.sin(2 * g)) * _rad;
  const e = 23.439 * _rad;
  final dec = math.asin(math.sin(e) * math.sin(l));
  final ra = math.atan2(math.cos(e) * math.sin(l), math.cos(l));
  final gmst = (18.697374558 + 24.06570982441908 * n) % 24;
  final ha = (gmst * 15 + lon) * _rad - ra;
  return math.asin(math.sin(lat * _rad) * math.sin(dec) + math.cos(lat * _rad) * math.cos(dec) * math.cos(ha)) / _rad;
}

/// 日落後切到夜間配色
bool isNight(DateTime t, double lat, double lon) => sunAltitude(t, lat, lon) < -1;
