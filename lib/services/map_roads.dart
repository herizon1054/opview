// 走過的路線只畫在道路上（2026-12-26）：讀離線地圖檔（PMTiles）裡的道路，把 GPS 位置對到路上。
//
//   RoadTiles：讀手機裡同一個地圖檔的第 14 級圖磚，只取道路；和畫面上的道路是同一份資料，線會疊在路上。
//     不看目前的縮放，縮小地圖時照樣對得準。解碼在背景 isolate，不卡畫面。
//   RoadSnap：選路（距離、行進方向、和上一點是否連得到），兩點之間沿著道路走，轉彎不會切過街角。
//     附近沒有道路（停車場、空地、地圖沒畫的路）→ 不畫；之後回到路上另起一段。
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

const _z = 14, _extent = 4096;
const _world = (1 << _z) * _extent; // 整個世界的寬（單位 = 圖磚內的格，台灣約 0.55 公尺）

double _ux(double lon) => (lon + 180) / 360 * _world;
double _uy(double lat) {
  final s = math.sin(lat * math.pi / 180);
  return (.5 - math.log((1 + s) / (1 - s)) / (4 * math.pi)) * _world;
}
double _toLon(double x) => x / _world * 360 - 180;
double _toLat(double y) => math.atan(_sinh(math.pi * (1 - 2 * y / _world))) * 180 / math.pi;
double _sinh(double v) => (math.exp(v) - math.exp(-v)) / 2;

/// 一條道路：全世界座標（單位見 [_world]），x, y, x, y…
class RoadLine {
  final String kind;
  /// 1 = 沿著點的順序單行、-1 = 反向、0 = 雙向
  final int oneway;
  /// 1 = 橋 / 高架、-1 = 隧道、0 = 平面：上下交叉的路不相連
  final int level;
  final Int32List pts;
  late final int minX, minY, maxX, maxY;
  RoadLine(this.kind, this.pts, {this.oneway = 0, this.level = 0}) {
    var a = pts[0], b = pts[1], c = a, d = b;
    for (var i = 2; i < pts.length; i += 2) {
      a = math.min(a, pts[i]); c = math.max(c, pts[i]);
      b = math.min(b, pts[i + 1]); d = math.max(d, pts[i + 1]);
    }
    minX = a; minY = b; maxX = c; maxY = d;
  }

  /// 測試用：由 [緯度, 經度] 建立
  factory RoadLine.of(List<(double, double)> p, {String kind = 'residential', int oneway = 0, int level = 0}) =>
      RoadLine(kind, Int32List.fromList([for (final (la, lo) in p) ...[_ux(lo).round(), _uy(la).round()]]),
          oneway: oneway, level: level);
}

// ───── 地圖檔 ─────

/// 地圖檔裡 (x, y) 這張圖磚的道路；沒有這張圖磚 = 空的。格式不對會丟例外
List<RoadLine> readRoadTile(String path, int x, int y) {
  final f = File(path).openSync();
  try {
    Uint8List read(int off, int len) {
      f.setPositionSync(off);
      final b = f.readSync(len);
      if (b.length != len) throw const FormatException('地圖檔不完整');
      return b;
    }
    final h = read(0, 127);
    final d = ByteData.sublistView(h);
    int u64(int at) => d.getUint64(at, Endian.little);
    if (String.fromCharCodes(h, 0, 7) != 'PMTiles' || h[7] != 3) throw const FormatException('不是 PMTiles v3');
    Uint8List unzip(Uint8List b, int how) => switch (how) {
      1 => b,
      2 => Uint8List.fromList(gzip.decode(b)),
      _ => throw FormatException('不支援的壓縮格式 $how'),
    };
    final id = _tileId(x, y);
    var off = u64(8), len = u64(16);
    for (var depth = 0; depth < 4; depth++) {
      final e = _find(unzip(read(off, len), h[97]), id);
      if (e == null) return const [];
      if (e.$1 > 0) return _roads(unzip(read(u64(56) + e.$2, e.$3), h[98]), x, y);
      off = u64(40) + e.$2; len = e.$3; // 下一層目錄
    }
    return const [];
  } finally {
    f.closeSync();
  }
}

/// PMTiles 的圖磚編號（Hilbert 曲線）
int _tileId(int x, int y) {
  var id = 0;
  for (var i = 0; i < _z; i++) { id += 1 << (2 * i); }
  for (var s = 1 << (_z - 1); s > 0; s >>= 1) {
    final rx = (x & s) > 0 ? 1 : 0, ry = (y & s) > 0 ? 1 : 0;
    id += s * s * ((3 * rx) ^ ry);
    if (ry == 0) {
      if (rx == 1) { x = s - 1 - (x & (s - 1)); y = s - 1 - (y & (s - 1)); }
      final t = x; x = y; y = t;
    }
  }
  return id;
}

/// 目錄裡找圖磚：(連續張數；0 = 下層目錄, 位移, 長度)
(int, int, int)? _find(Uint8List dir, int id) {
  final r = _Pb(dir);
  final n = r.varint();
  final ids = Int64List(n), run = Int64List(n), len = Int64List(n), off = Int64List(n);
  for (var i = 0, a = 0; i < n; i++) { ids[i] = a += r.varint(); }
  for (var i = 0; i < n; i++) { run[i] = r.varint(); }
  for (var i = 0; i < n; i++) { len[i] = r.varint(); }
  for (var i = 0; i < n; i++) {
    final v = r.varint();
    off[i] = v == 0 && i > 0 ? off[i - 1] + len[i - 1] : v - 1;
  }
  var lo = 0, hi = n - 1;
  while (lo <= hi) {
    final m = (lo + hi) >> 1;
    if (ids[m] <= id) { lo = m + 1; } else { hi = m - 1; }
  }
  if (hi < 0) return null;
  if (run[hi] > 0 && id - ids[hi] >= run[hi]) return null;
  return (run[hi], off[hi], len[hi]);
}

/// protobuf 讀取（只有向量圖磚用得到的部分）。下面 case 的數字 = 欄位編號 × 8 + 型別（0 整數、2 長度＋內容）
class _Pb {
  final Uint8List b;
  int p, end;
  _Pb(this.b, [this.p = 0, int? end]) : end = end ?? b.length;
  bool get more => p < end;
  int varint() {
    var v = 0, s = 0;
    while (true) {
      final c = b[p++];
      v |= (c & 127) << s;
      if (c < 128) return v;
      s += 7;
    }
  }
  _Pb sub() { final n = varint(); final r = _Pb(b, p, p + n); p += n; return r; }
  void skip(int wire) {
    switch (wire) {
      case 0: varint();
      case 1: p += 8;
      case 2: final n = varint(); p += n;
      case 5: p += 4;
      default: throw const FormatException('圖磚格式錯誤');
    }
  }
  String text() => String.fromCharCodes(b, p, end); // 只比對英文代碼
}

List<RoadLine> _roads(Uint8List tile, int tx, int ty) {
  final r = _Pb(tile);
  while (r.more) {
    final t = r.varint();
    if (t != (3 << 3 | 2)) { r.skip(t & 7); continue; }
    final layer = r.sub();
    var name = '', extent = _extent;
    final keys = <String>[], values = <Object?>[], features = <_Pb>[];
    while (layer.more) {
      final k = layer.varint();
      switch (k) {
        case 10: name = layer.sub().text();
        case 18: features.add(layer.sub());
        case 26: keys.add(layer.sub().text());
        case 34: values.add(_value(layer.sub()));
        case 40: extent = layer.varint();
        default: layer.skip(k & 7);
      }
    }
    if (name != 'road') continue;
    final out = <RoadLine>[];
    for (final f in features) { _feature(f, keys, values, extent, tx, ty, out); }
    return out;
  }
  return const [];
}

Object? _value(_Pb v) {
  Object? o;
  while (v.more) {
    final k = v.varint();
    switch (k) {
      case 10: o = v.sub().text();
      case 32 || 40: o = v.varint();
      case 48: final n = v.varint(); o = (n >>> 1) ^ -(n & 1);
      case 21: o = ByteData.sublistView(v.b, v.p, v.p + 4).getFloat32(0, Endian.little).round(); v.p += 4;
      case 25: o = ByteData.sublistView(v.b, v.p, v.p + 8).getFloat64(0, Endian.little).round(); v.p += 8;
      default: v.skip(k & 7);
    }
  }
  return o;
}

void _feature(_Pb f, List<String> keys, List<Object?> values, int extent, int tx, int ty, List<RoadLine> out) {
  var kind = '', oneway = 0, level = 0, type = 0;
  _Pb? geo;
  while (f.more) {
    final k = f.varint();
    switch (k) {
      case 18:
        final t = f.sub();
        while (t.more) {
          final key = keys[t.varint()], v = values[t.varint()];
          switch (key) {
            case 'kind': kind = '$v';
            case 'oneway': oneway = v is int ? v : 0;
            case 'bridge': level = 1;
            case 'tunnel': level = -1;
          }
        }
      case 24: type = f.varint();
      case 34: geo = f.sub();
      default: f.skip(k & 7);
    }
  }
  if (type != 2 || geo == null || kind == 'pedestrian') return; // 行人徒步區不是車道
  final g = geo;
  var x = 0, y = 0;
  var line = <int>[];
  void flush() {
    if (line.length >= 4) out.add(RoadLine(kind, Int32List.fromList(line), oneway: oneway, level: level));
    line = [];
  }
  int zig() { final n = g.varint(); return (n >>> 1) ^ -(n & 1); }
  while (g.more) {
    final c = g.varint(), op = c & 7;
    if (op == 7) continue;
    for (var i = c >> 3; i > 0; i--) {
      if (op == 1) flush();
      x += zig(); y += zig();
      line..add(tx * _extent + (x * _extent / extent).round())..add(ty * _extent + (y * _extent / extent).round());
    }
  }
  flush();
}

/// 車子附近的道路。圖磚一張約 2.2 公里見方；快到邊界時先讀下一張
class RoadTiles {
  static const _keep = 9;
  String? _path;
  final _tiles = <(int, int), List<RoadLine>>{};
  final _loading = <(int, int)>{};

  static Set<(int, int)> _cover(double lat, double lon, double meters) {
    final u = meters / _metersPerUnit(lat), x = _ux(lon), y = _uy(lat);
    return {for (final dx in [-u, u]) for (final dy in [-u, u])
      (((x + dx) / _extent).floor(), ((y + dy) / _extent).floor())};
  }

  /// 目前位置的道路；圖磚還在讀 = null（這一筆先不畫，讀好後會沿路補上）
  List<RoadLine>? near(String path, double lat, double lon) {
    if (path != _path) { _path = path; _tiles.clear(); _loading.clear(); }
    for (final t in _cover(lat, lon, 500)) { if (!_tiles.containsKey(t)) unawaited(_load(path, t)); }
    final need = _cover(lat, lon, 80);
    if (!need.every(_tiles.containsKey)) return null;
    for (final t in need) { _tiles[t] = _tiles.remove(t)!; } // 最近用過的放最後
    while (_tiles.length > _keep) { _tiles.remove(_tiles.keys.first); }
    return [for (final l in _tiles.values) ...l];
  }

  Future<void> _load(String path, (int, int) t) async {
    if (!_loading.add(t)) return;
    List<RoadLine> r;
    try {
      r = await Isolate.run(() => readRoadTile(path, t.$1, t.$2));
    } catch (_) {
      r = const []; // 讀不到就當成沒有路：不畫，不影響地圖
    }
    if (path != _path) return;
    _loading.remove(t);
    _tiles[t] = r;
  }
}

double _metersPerUnit(double lat) => 40075016.686 * math.cos(lat * math.pi / 180) / _world;

// ───── 對到路上 ─────

/// 要加到路線的點（經度, 緯度）；fresh = 另起一段
class SnapStep {
  final bool fresh;
  final List<(double, double)> points;
  const SnapStep(this.fresh, this.points);
}

class _Seg {
  final RoadLine line;
  final int i; // 起點在 line.pts 的第幾個點
  final double ax, ay, bx, by, len;
  _Seg(this.line, this.i, this.ax, this.ay, this.bx, this.by)
      : len = math.sqrt((bx - ax) * (bx - ax) + (by - ay) * (by - ay));
  bool get first => i == 0;
  bool get last => i == line.pts.length ~/ 2 - 2;

  /// 最近點：(距離, 比例 0～1)
  (double, double) near(double x, double y) {
    final dx = bx - ax, dy = by - ay;
    final t = len < 1e-6 ? 0.0 : (((x - ax) * dx + (y - ay) * dy) / (len * len)).clamp(0.0, 1.0).toDouble();
    final ex = ax + dx * t - x, ey = ay + dy * t - y;
    return (math.sqrt(ex * ex + ey * ey), t);
  }
}

class RoadSnap {
  /// 離道路中心線多遠以內算在路上（公尺）：寬的路半邊約 12 公尺，加上手機 GPS 誤差
  static const maxOff = 25.0;
  /// 巷道、停車場通道：路窄，放近一點
  static const maxOffService = 12.0;
  /// 兩筆相距超過這個距離就另起一段（隧道、GPS 中斷）
  static const maxGap = 300.0;
  static const _touch = 1.5; // 公尺：圖磚座標會取整，端點差一點也算相連

  double? _lat, _lon; // 上一個路上的點
  int _level = 0;
  double? _rawLat, _rawLon;
  int _miss = 0, _jump = 0;

  void reset() { _lat = _lon = _rawLat = _rawLon = null; _miss = _jump = 0; }

  void _lost() { if (++_miss >= 3) _lat = _lon = null; } // 離開道路一陣子：回來時另起一段

  /// 新的一筆 GPS；null = 不用畫。speed：公尺/秒；heading：度，沒有 = 負數或 NaN
  SnapStep? add(double lat, double lon, {required double speed, required double heading, required List<RoadLine> roads}) {
    final m = _metersPerUnit(lat), ox = _ux(lon), oy = _uy(lat);
    // 停等時的飄移不記（沒有車速的定位回報 0，真的在動時距離會超過 15 公尺）
    if (_rawLat != null && _lat != null && !(speed >= 1)) {
      if (_hyp((_ux(_rawLon!) - ox) * m, (_uy(_rawLat!) - oy) * m) < 15) return null;
    }
    var px = _lon == null ? 0.0 : (_ux(_lon!) - ox) * m, py = _lat == null ? 0.0 : (_uy(_lat!) - oy) * m;
    if (_hyp(px, py) > maxGap) { _lat = _lon = null; px = py = 0; }
    final prev = _lat != null;

    // 上一點到這一點附近的路段（公尺，原點 = 這一筆 GPS，x 向東、y 向南）
    const pad = 60.0;
    final x0 = math.min(0.0, px) - pad, x1 = math.max(0.0, px) + pad, y0 = math.min(0.0, py) - pad, y1 = math.max(0.0, py) + pad;
    final segs = <_Seg>[];
    for (final l in roads) {
      if ((l.minX - ox) * m > x1 || (l.maxX - ox) * m < x0 || (l.minY - oy) * m > y1 || (l.maxY - oy) * m < y0) continue;
      final p = l.pts;
      for (var i = 0; i + 3 < p.length; i += 2) {
        final ax = (p[i] - ox) * m, ay = (p[i + 1] - oy) * m, bx = (p[i + 2] - ox) * m, by = (p[i + 3] - oy) * m;
        if (math.min(ax, bx) > x1 || math.max(ax, bx) < x0 || math.min(ay, by) > y1 || math.max(ay, by) < y0) continue;
        segs.add(_Seg(l, i ~/ 2, ax, ay, bx, by));
      }
    }

    // 候選：每條路取最近的一點；行進方向差太多的不要
    final best = <RoadLine, (double, int, double)>{}; // 分數（公尺）, 路段, 比例
    final useDir = speed >= 3 && heading.isFinite && heading >= 0;
    for (var k = 0; k < segs.length; k++) {
      final s = segs[k];
      final service = s.line.kind == 'service' || s.line.kind == 'track';
      final (d, t) = s.near(0, 0);
      if (d > (service ? maxOffService : maxOff) || s.len < 1e-6) continue;
      var score = d + (service ? 5 : 0);
      if (useDir) {
        final dir = math.atan2(s.bx - s.ax, s.ay - s.by) * 180 / math.pi; // 路段方向，正北 = 0
        final diff = ((heading - dir + 540) % 360 - 180).abs(); // 0～180
        final axis = math.min(diff, 180 - diff);
        if (axis > 60) continue;
        score += axis / 6;
        if (s.line.oneway == 1 && diff > 120 || s.line.oneway == -1 && diff < 60) score += 20; // 對向車道
      }
      final b = best[s.line];
      if (b == null || score < b.$1) best[s.line] = (score, k, t);
    }
    if (best.isEmpty) { _lost(); return null; }
    final cand = best.values.toList()..sort((a, b) => a.$1.compareTo(b.$1));
    if (cand.length > 8) cand.length = 8;

    List<(double, double)>? path;
    var pick = cand.first;
    if (prev) {
      final g = _Graph(segs, px, py, _level, [for (final c in cand) (c.$2, c.$3)]);
      var low = double.infinity;
      for (var c = 0; c < cand.length; c++) {
        final s = segs[cand[c].$2], t = cand[c].$3;
        final x = s.ax + (s.bx - s.ax) * t, y = s.ay + (s.by - s.ay) * t;
        final far = _hyp(x - px, y - py);
        List<(double, double)>? way;
        var cost = cand[c].$1;
        final len = g.lengthTo(c);
        if (len <= far * 1.6 + 25) {
          way = g.pathTo(c);
          cost += (len - far) / 4; // 繞路的比較不像
        } else if (_alongRoad(segs, px, py, x, y, far)) {
          way = [(x, y)];
          cost += 8;
        } else {
          cost += 20;
        }
        if (cost < low) { low = cost; pick = cand[c]; path = way; }
      }
      // 連不到上一點：可能只是這一筆 GPS 偏了，連續兩筆才換過去
      if (path == null && ++_jump < 2) return null;
    }
    _jump = 0;
    final s = segs[pick.$2];
    final x = s.ax + (s.bx - s.ax) * pick.$3, y = s.ay + (s.by - s.ay) * pick.$3;
    (double, double) geo((double, double) p) => (_toLon(ox + p.$1 / m), _toLat(oy + p.$2 / m));
    final fresh = path == null;
    final (lo, la) = geo((x, y));
    _miss = 0;
    _rawLat = lat; _rawLon = lon;
    if (!fresh && _hyp(x - px, y - py) < 3) return null; // 幾乎沒動
    _lat = la; _lon = lo; _level = s.line.level;
    return SnapStep(fresh, fresh ? [(lo, la)] : [for (final p in path) geo(p)]);
  }

  static double _hyp(double x, double y) => math.sqrt(x * x + y * y);

  /// 兩點直接連起來，整段都貼著道路（圖磚邊界的接縫）
  static bool _alongRoad(List<_Seg> segs, double ax, double ay, double bx, double by, double far) {
    if (far > 60) return false;
    final n = math.max(1, (far / 5).ceil());
    for (var i = 0; i <= n; i++) {
      final x = ax + (bx - ax) * i / n, y = ay + (by - ay) * i / n;
      if (!segs.any((s) => s.near(x, y).$1 < 4)) return false;
    }
    return true;
  }
}

/// 附近道路的路網：從上一點沿著道路走到各候選點的最短路線
class _Graph {
  final _x = <double>[], _y = <double>[];
  final _edges = <List<(int, double)>>[];
  final _goal = <int>[];
  late final List<double> _dist;
  late final List<int> _from;

  int _node(double x, double y) { _x.add(x); _y.add(y); _edges.add([]); return _x.length - 1; }
  void _link(int a, int b) {
    final d = RoadSnap._hyp(_x[a] - _x[b], _y[a] - _y[b]);
    _edges[a].add((b, d)); _edges[b].add((a, d));
  }

  _Graph(List<_Seg> segs, double px, double py, int level, List<(int, double)> goals) {
    final cuts = List.generate(segs.length, (_) => <(double, int)>[]); // 每個路段上的節點：(比例, 節點)
    int cut(int k, double t) {
      final s = segs[k];
      final n = _node(s.ax + (s.bx - s.ax) * t, s.ay + (s.by - s.ay) * t);
      cuts[k].add((t, n));
      return n;
    }
    final vertex = <(RoadLine, int), int>{};
    for (var k = 0; k < segs.length; k++) {
      final s = segs[k];
      cuts[k].add((0, vertex.putIfAbsent((s.line, s.i), () => _node(s.ax, s.ay))));
      cuts[k].add((1, vertex.putIfAbsent((s.line, s.i + 1), () => _node(s.bx, s.by))));
    }
    // 不同道路相接的地方：同一層的交叉口，或端點接端點（橋接平面道路）
    for (var i = 0; i < segs.length; i++) {
      final a = segs[i];
      for (var j = i + 1; j < segs.length; j++) {
        final b = segs[j];
        if (identical(a.line, b.line)) continue;
        const e = RoadSnap._touch;
        if (math.min(a.ax, a.bx) > math.max(b.ax, b.bx) + e || math.max(a.ax, a.bx) < math.min(b.ax, b.bx) - e ||
            math.min(a.ay, a.by) > math.max(b.ay, b.by) + e || math.max(a.ay, a.by) < math.min(b.ay, b.by) - e) { continue; }
        void end(int k, double t, _Seg s, int o) {
          final (d, u) = segs[o].near(s.ax + (s.bx - s.ax) * t, s.ay + (s.by - s.ay) * t);
          if (d > e) return;
          final w = segs[o];
          final atEnd = w.first && u * w.len < e || w.last && (1 - u) * w.len < e;
          if (atEnd || a.line.level == b.line.level) _link(cut(k, t), cut(o, u));
        }
        if (a.first) end(i, 0, a, j);
        if (a.last) end(i, 1, a, j);
        if (b.first) end(j, 0, b, i);
        if (b.last) end(j, 1, b, i);
        if (a.line.level != b.line.level) continue;
        final rx = a.bx - a.ax, ry = a.by - a.ay, sx = b.bx - b.ax, sy = b.by - b.ay;
        final c = rx * sy - ry * sx;
        if (c.abs() < 1e-6) continue;
        final t = ((b.ax - a.ax) * sy - (b.ay - a.ay) * sx) / c, u = ((b.ax - a.ax) * ry - (b.ay - a.ay) * rx) / c;
        if (t >= -.001 && t <= 1.001 && u >= -.001 && u <= 1.001) {
          _link(cut(i, t.clamp(0.0, 1.0).toDouble()), cut(j, u.clamp(0.0, 1.0).toDouble()));
        }
      }
    }
    final start = _node(px, py);
    for (var k = 0; k < segs.length; k++) {
      final (d, t) = segs[k].near(px, py);
      if (d > RoadSnap._touch) continue;
      final s = segs[k];
      final atEnd = s.first && t * s.len < RoadSnap._touch || s.last && (1 - t) * s.len < RoadSnap._touch;
      if (s.line.level == level || atEnd) _link(start, cut(k, t));
    }
    for (final (k, t) in goals) { _goal.add(cut(k, t)); }
    for (final c in cuts) {
      c.sort((a, b) => a.$1.compareTo(b.$1));
      for (var i = 1; i < c.length; i++) { _link(c[i - 1].$2, c[i].$2); }
    }
    // Dijkstra（節點只有幾百個，直接找最小值）
    final n = _x.length;
    _dist = List.filled(n, double.infinity);
    _from = List.filled(n, -1);
    final done = List.filled(n, false);
    final open = <int>{start};
    _dist[start] = 0;
    while (open.isNotEmpty) {
      var a = open.first;
      for (final o in open) { if (_dist[o] < _dist[a]) a = o; }
      open.remove(a);
      done[a] = true;
      for (final (b, d) in _edges[a]) {
        if (done[b] || _dist[a] + d >= _dist[b]) continue;
        _dist[b] = _dist[a] + d;
        _from[b] = a;
        open.add(b);
      }
    }
  }

  double lengthTo(int goal) => _dist[_goal[goal]];

  /// 上一點之後的每個轉折點，到目標為止
  List<(double, double)> pathTo(int goal) {
    final out = <(double, double)>[];
    for (var n = _goal[goal]; _from[n] >= 0; n = _from[n]) { out.add((_x[n], _y[n])); }
    return out.reversed.toList();
  }
}
