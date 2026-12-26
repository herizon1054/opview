// 走過的路線只畫在道路上：對路、沿路走、離開道路不畫；讀地圖檔（PMTiles）裡的道路
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:opview/services/map_follow.dart';
import 'package:opview/services/map_roads.dart';

const _m = 1 / 111320; // 緯度 1 公尺
final _e = _m / math.cos(24 * math.pi / 180); // 經度 1 公尺
/// 以 (24, 120) 為原點，向東 x、向北 y 公尺
(double, double) _p(double x, double y) => (24 + y * _m, 120 + x * _e);
RoadLine _road(List<(double, double)> p, {String kind = 'residential', int oneway = 0, int level = 0}) =>
    RoadLine.of([for (final (x, y) in p) _p(x, y)], kind: kind, oneway: oneway, level: level);

class _Car {
  final List<RoadLine> roads;
  final snap = RoadSnap(), trail = MapTrail();
  _Car(this.roads);
  SnapStep? go(double x, double y, {double speed = 10, double heading = -1}) {
    final (la, lo) = _p(x, y);
    final s = snap.add(la, lo, speed: speed, heading: heading, roads: roads);
    if (s != null) {
      for (final (i, (lon, lat)) in s.points.indexed) { trail.add(lat, lon, fresh: s.fresh && i == 0, step: 1); }
    }
    return s;
  }
  /// 畫出來的線（公尺）
  List<List<(double, double)>> get lines => [
    for (final j in [trail.doneJson, trail.liveJson])
      for (final l in jsonDecode(j)['coordinates'] as List)
        [for (final p in l as List) (((p[0] as num) - 120) / _e, ((p[1] as num) - 24) / _m)],
  ];
}

void main() {
  test('GPS beside the road is drawn on the road', () {
    final c = _Car([_road([(0, 0), (0, 500)])]);
    for (var i = 0; i < 20; i++) { c.go(i.isEven ? 9 : -7, i * 10, heading: 0); } // 左右飄
    final l = c.lines.single;
    expect(l.every((p) => p.$1.abs() < 1), isTrue);
    expect(l.last.$2 - l.first.$2, closeTo(190, 2));
  });

  test('turning at a junction follows the corner, also when the through road has no point there', () {
    // 圖磚簡化後，直行的路在路口沒有頂點
    final c = _Car([_road([(0, 0), (0, 400)]), _road([(0, 200), (300, 200)])]);
    c.go(0, 160, heading: 0);
    c.go(2, 185, heading: 10);
    c.go(16, 202, heading: 80); // 直線會切過街角
    c.go(40, 200, heading: 90);
    expect(c.lines.single.any((p) => p.$1.abs() < 1.5 && (p.$2 - 200).abs() < 1.5), isTrue);
    expect(c.lines.single.every((p) => p.$1.abs() < 1.5 || (p.$2 - 200).abs() < 1.5), isTrue);
  });

  test('off the road: nothing is drawn; back on a road starts a new line', () {
    final c = _Car([_road([(0, 0), (0, 300)]), _road([(200, 0), (200, 300)])]);
    for (var y = 0; y <= 100; y += 20) { c.go(0, y.toDouble(), heading: 0); }
    for (var x = 40; x <= 160; x += 20) { expect(c.go(x.toDouble(), 100, speed: 5, heading: 90), isNull); } // 停車場
    for (var y = 100; y <= 200; y += 20) { c.go(200, y.toDouble(), heading: 0); }
    expect(c.lines, hasLength(2));
    for (final l in c.lines) { expect(l.every((p) => p.$1.abs() < 1 || (p.$1 - 200).abs() < 1), isTrue); }
  });

  test('one bad fix near another road does not jump over', () {
    final c = _Car([_road([(0, 0), (0, 400)]), _road([(30, 0), (30, 400)])]);
    for (var i = 0; i < 20; i++) { c.go(i == 10 ? 27 : 0, i * 15, heading: 0); }
    expect(c.lines.single.every((p) => p.$1.abs() < 1), isTrue);
  });

  test('a bridge over the road and the opposite carriageway are not taken', () {
    final c = _Car([
      _road([(0, 0), (0, 400)], kind: 'primary', oneway: 1), // 北上
      _road([(-12, 400), (-12, 0)], kind: 'primary', oneway: 1), // 南下
      _road([(-200, 200), (200, 200)], kind: 'trunk', level: 1), // 上方高架
    ]);
    for (var i = 0; i < 26; i++) { c.go(-7, i * 15, heading: i == 13 ? 50 : 0); }
    expect(c.lines.single.every((p) => p.$1.abs() < 1), isTrue);
  });

  test('standing still adds nothing; turning back keeps the driven line', () {
    final c = _Car([_road([(0, 0), (0, 400)])]);
    for (var i = 0; i <= 10; i++) { c.go(0, i * 10, heading: 0); }
    expect(c.go(5, 108, speed: 0), isNull);
    for (var i = 9; i >= 3; i--) { c.go(0, i * 10, heading: 180); }
    expect(c.lines.single.map((p) => p.$2).reduce(math.max), closeTo(100, 1.5)); // 迴轉不會把線縮回去
  });

  test('long gaps start a new line', () {
    final c = _Car([_road([(0, 0), (0, 2000)])]);
    c.go(0, 0, heading: 0); c.go(0, 20, heading: 0);
    expect(c.go(0, 900, heading: 0)!.fresh, isTrue);
  });

  test('reads roads from the map file, any zoom of the view', () async {
    final dir = Directory.systemTemp.createTempSync('roads');
    addTearDown(() => dir.deleteSync(recursive: true));
    const x = 13653, y = 7061; // 24N 120E 附近
    final f = File('${dir.path}/a.pmtiles')..writeAsBytesSync(_pmtiles(x, y));
    final roads = readRoadTile(f.path, x, y);
    expect(roads, hasLength(2)); // 行人徒步區、建築物不算
    expect((roads[0].kind, roads[0].oneway, roads[0].level), ('primary', -1, 1));
    expect(roads[0].pts, [x * 4096 + 100, y * 4096 + 200, x * 4096 + 400, y * 4096 + 150]);
    expect((roads[1].kind, roads[1].oneway, roads[1].level), ('service', 0, 0));
    expect(readRoadTile(f.path, x + 1, y), isEmpty);
    expect(() => readRoadTile((File('${dir.path}/b')..writeAsBytesSync(List.filled(200, 1))).path, x, y), throwsFormatException);

    // 第一次要等背景讀取；讀好後直接給
    final t = RoadTiles();
    final lat = math.atan((math.exp(math.pi * (1 - 2 * (y + .5) / 16384)) - math.exp(-math.pi * (1 - 2 * (y + .5) / 16384))) / 2) * 180 / math.pi;
    const lon = (x + .5) / 16384 * 360 - 180;
    expect(t.near(f.path, lat, lon), isNull);
    List<RoadLine>? r;
    for (var i = 0; i < 100 && r == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      r = t.near(f.path, lat, lon);
    }
    expect(r, hasLength(2));
  });
}

// ───── 最小的 PMTiles：一張第 14 級圖磚 ─────
List<int> _v(int n) { final o = <int>[]; while (n > 127) { o.add(n & 127 | 128); n >>= 7; } return o..add(n); }
List<int> _msg(int field, List<int> b) => [..._v(field << 3 | 2), ..._v(b.length), ...b];
int _zig(int n) => n < 0 ? -2 * n - 1 : 2 * n;

List<int> _tile() {
  List<int> feature(List<int> tags, List<int> geo) => _msg(2, [
    ..._msg(2, [for (final t in tags) ..._v(t)]), ..._v(3 << 3), 2, ..._msg(4, [for (final g in geo) ..._v(g)])]);
  List<int> str(String s) => _msg(4, _msg(1, utf8.encode(s)));
  List<int> line(int x, int y, int dx, int dy) => [9, _zig(x), _zig(y), 10, _zig(dx), _zig(dy)];
  final road = [
    ..._msg(1, utf8.encode('road')),
    ...feature([0, 0, 1, 1, 2, 2], line(100, 200, 300, -50)),
    ...feature([0, 3], line(0, 0, 10, 10)), // 行人徒步區
    ...feature([0, 4], line(500, 500, 10, 10)),
    for (final k in ['kind', 'oneway', 'bridge']) ..._msg(3, utf8.encode(k)),
    ...str('primary'), ..._msg(4, [6 << 3, _zig(-1)]), ..._msg(4, [5 << 3, 1]), ...str('pedestrian'), ...str('service'),
    ..._v(5 << 3), ..._v(4096), ..._v(15 << 3), 2,
  ];
  return [..._msg(3, _msg(1, utf8.encode('building'))), ..._msg(3, road)];
}

Uint8List _pmtiles(int x, int y) {
  // Hilbert 編號（和正式程式分開寫，互相驗證）
  var id = ((1 << 28) - 1) ~/ 3, tx = x, ty = y;
  for (var s = 8192; s > 0; s ~/= 2) {
    final rx = (tx & s) > 0 ? 1 : 0, ry = (ty & s) > 0 ? 1 : 0;
    id += s * s * ((3 * rx) ^ ry);
    if (ry == 0) { if (rx == 1) { tx = 16383 - tx; ty = 16383 - ty; } (tx, ty) = (ty, tx); }
  }
  final tile = gzip.encode(_tile());
  final leaf = gzip.encode([..._v(1), ..._v(id), 1, ..._v(tile.length), 1]);
  final root = gzip.encode([..._v(1), ..._v(id - 5), 0, ..._v(leaf.length), 1]); // 經過一層下層目錄
  final h = ByteData(127);
  for (final (i, c) in 'PMTiles'.codeUnits.indexed) { h.setUint8(i, c); }
  h.setUint8(7, 3);
  void u(int at, int v) => h.setUint64(at, v, Endian.little);
  u(8, 127); u(16, root.length); u(40, 127 + root.length); u(48, leaf.length);
  u(56, 127 + root.length + leaf.length); u(64, tile.length);
  h.setUint8(97, 2); h.setUint8(98, 2);
  return Uint8List.fromList([...h.buffer.asUint8List(), ...root, ...leaf, ...tile]);
}
