// 離線地圖：跟車計算、日夜、下載（續傳 / 檢查碼 / 更新）、直向版面與設定
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:opview/common/i18n.dart';
import 'package:opview/selfdrive/ui/onroad/augmented_road_view.dart';
import 'package:opview/selfdrive/ui/onroad/dashboard_hud.dart' show BlinkerArrow, DashboardCard;
import 'package:opview/selfdrive/ui/onroad/hud_renderer.dart';
import 'package:opview/selfdrive/ui/onroad/offline_map_view.dart';
import 'package:opview/selfdrive/ui/settings/map_regions.dart';
import 'package:opview/selfdrive/ui/settings/viewer_settings_dialog.dart';
import 'package:opview/selfdrive/ui/ui_palette.dart';
import 'package:opview/services/map_follow.dart';
import 'package:opview/services/offline_map.dart';
import 'package:opview/services/viewer_settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:opview/selfdrive/ui/ui_state.dart';
import 'golden/mock_ui_state.dart';

const _sha = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

MapRegion _region(String id, String zh, String en, List<double> box, {int size = 57253984, String version = '20261224', String sha = _sha}) =>
    MapRegion(id: id, zh: zh, en: en, version: version, file: '$id-$version-${sha.substring(0, 8)}.pmtiles', sha256: sha, size: size,
        poly: [[box[0], box[1], box[0], box[3], box[2], box[3], box[2], box[1]]]);

final _tw = _region('taiwan', '台灣', 'Taiwan', [118, 21.5, 122.5, 26.5]);
final _jp = _region('japan', '日本', 'Japan', [122.6, 24, 146, 46], size: 700 * 1048576);

Position _pos(double lat, double lon, {double speed = 0, double heading = 0, double accuracy = 5}) => Position(
    latitude: lat, longitude: lon, timestamp: DateTime(2026), accuracy: accuracy, altitude: 0, altitudeAccuracy: 0,
    heading: heading, headingAccuracy: 1, speed: speed, speedAccuracy: 0);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final map = OfflineMap.instance;

  group('follow', () {
    test('heading only updates while moving; north-up keeps bearing 0', () {
      final f = MapFollow()..update(lat: 24, lon: 120.6, speed: 10, heading: 90);
      expect(f.camera(headingUp: true).bearing, 90);
      f.update(lat: 24, lon: 120.6, speed: .3, heading: 271); // 停等：GPS 方向亂跳
      expect(f.heading, 90);
      f.update(lat: 24, lon: 120.6, speed: 10, heading: -1); // 沒有方向
      expect(f.heading, 90);
      expect(f.camera(headingUp: false).bearing, 0);
    });

    test('position is led by about one second, never more than maxLead, none when stopped', () {
      final f = MapFollow()..update(lat: 24, lon: 120.6, speed: 20, heading: 0);
      expect((f.camera(headingUp: true).lat - 24) * 111320, closeTo(20, .5));
      final g = MapFollow()..update(lat: 24, lon: 120.6, speed: 90, heading: 90);
      expect(g.camera(headingUp: true).lat, closeTo(24, 1e-6));
      expect((g.camera(headingUp: true).lon - 120.6) * 111320 * .9135, closeTo(MapFollow.maxLead, .5));
      final s = MapFollow()..update(lat: 24, lon: 120.6, speed: 0, heading: 0);
      expect(s.camera(headingUp: true).lat, 24);
    });

    test('trail: straight parts merge, turns add points, gaps start a new line, stops add nothing', () {
      final t = MapTrail();
      const m = 1 / 111320;
      for (var i = 0; i <= 10; i++) { t.add(24 + i * 10 * m, 120); } // 直走 100 m
      expect(t.points, 2);
      expect(t.add(24 + 101 * m, 120), isFalse); // 停等飄移
      for (var i = 1; i <= 5; i++) { t.add(24 + 100 * m, 120 + i * 10 * m); } // 右轉
      expect(t.points, 3);
      final rev = t.doneRev;
      t.add(24.1, 120.1); // 出隧道：離太遠
      expect(t.doneRev, rev + 1);
      t.add(24.1 + 20 * m, 120.1);
      expect((jsonDecode(t.doneJson)['coordinates'] as List).length, 1);
      expect((jsonDecode(t.liveJson)['coordinates'] as List).single, hasLength(2));
      t.clear();
      expect(t.points, 0);
    });

    test('trail: long drives stay bounded and chunks connect', () {
      final t = MapTrail();
      for (var i = 0; i < 30000; i++) { t.add(20 + i * .0002, 120 + (i.isEven ? 0 : .0002)); } // 一直轉彎
      expect(t.points, lessThanOrEqualTo(MapTrail.maxPoints + MapTrail.chunk));
      final lines = jsonDecode(t.doneJson)['coordinates'] as List;
      expect((lines[0] as List).last, (lines[1] as List).first);
    });

    test('zooms out with speed, continuous', () {
      var last = 99.0;
      for (var k = 0; k <= 140; k++) {
        final z = MapFollow.zoomFor(k / 3.6);
        expect(z, lessThanOrEqualTo(last));
        if (k > 0) expect(last - z, lessThan(.05));
        last = z;
      }
    });

    test('day and night in Taiwan', () {
      bool n(int h, [int m = 0]) => isNight(DateTime.utc(2026, 12, 24, h - 8, m), 24.16, 120.65);
      expect(n(12), isFalse);
      expect(n(16, 30), isFalse);
      expect(n(18), isTrue); // 台中 12/24 日落約 17:19
      expect(isNight(DateTime.utc(2026, 12, 24, 15), 24.16, 120.65), isTrue);
      expect(sunAltitude(DateTime.utc(2026, 6, 21, 4), 23.44, 120), closeTo(90, 2)); // 夏至正午在北回歸線上
    });
  });

  test('catalog entry: file name, checksum and area must be well formed', () {
    final ok = _tw.toJson();
    expect(MapRegion.fromJson(jsonDecode(jsonEncode(ok)))?.date, '2026-12-24');
    expect(MapRegion.fromJson({...ok, 'file': '../x.pmtiles'}), isNull);
    expect(MapRegion.fromJson({...ok, 'file': 'a/b.pmtiles'}), isNull);
    expect(MapRegion.fromJson({...ok, 'sha256': 'x'}), isNull);
    expect(MapRegion.fromJson({...ok, 'size': 0}), isNull);
    expect(MapRegion.fromJson({...ok, 'poly': []}), isNull);
    expect(MapRegion.fromJson({...ok, 'poly': [[1, 2, 3]]}), isNull);
    expect(MapRegion.fromJson('x'), isNull);
    expect(_jp.sizeText, '700 MB');
  });

  test('region at a position: inside, outside, smaller one wins when overlapping', () {
    final all = [_tw, _jp];
    expect(MapRegion.at(all, 24.16, 120.65)?.id, 'taiwan');
    expect(MapRegion.at(all, 35.68, 139.77)?.id, 'japan');
    expect(MapRegion.at(all, 37.77, -122.4), isNull);
    final city = _region('city', 'c', 'c', [139, 35, 140, 36]);
    expect(MapRegion.at([_jp, city], 35.68, 139.77)?.id, 'city');
  });

  group('download', () {
    late Directory dir;
    final body = List<int>.generate(5000, (i) => i % 251);
    String sha(List<int> b) => sha256.convert(b).toString();
    var requests = <http.BaseRequest>[];
    MapRegion reg(String id, List<int> b, {String version = '20261224', String? digest}) =>
        _region(id, id, id, [0, 0, 1, 1], size: b.length, version: version, sha: digest ?? sha(b));
    void serve(Map<MapRegion, List<int>> files) {
      requests = [];
      map.clientFactory = () => MockClient((r) async {
        requests.add(r);
        if (r.url.toString() == mapCatalogUrl) {
          return http.Response.bytes(utf8.encode(jsonEncode({'maps': files.keys.toList()})), 200);
        }
        final data = files.entries.where((e) => e.key.url == r.url.toString()).firstOrNull?.value;
        if (data == null) return http.Response('', 404);
        final range = r.headers['Range'];
        final from = range == null ? 0 : int.parse(range.substring(6, range.length - 1));
        return http.Response.bytes(data.sublist(from), range == null ? 200 : 206);
      });
    }

    setUp(() {
      dir = Directory.systemTemp.createTempSync('opview_map');
      map.dirFactory = () async => Directory('${dir.path}/map');
      map.debugReset(const MapState());
    });
    tearDown(() { map.debugReset(const MapState()); dir.deleteSync(recursive: true); });
    File fileOf(String id) => File(map.pathOf(map.state.value.installedOf(id)!));

    test('several regions side by side; update replaces only its own file; survives a restart; delete', () async {
      final a = reg('aa', body), b = reg('bb', body.reversed.toList());
      serve({a: body, b: body.reversed.toList()});
      await map.refreshCatalog();
      expect(map.state.value.catalog.length, 2);
      await map.download(a);
      await map.download(b);
      expect(map.state.value.installed.map((r) => r.id), ['aa', 'bb']);
      expect(fileOf('aa').readAsBytesSync(), body);
      final old = fileOf('aa');
      final next = [...body, 1];
      final a2 = reg('aa', next, version: '20270301');
      serve({a2: next, b: body.reversed.toList()});
      await map.refreshCatalog();
      expect(map.state.value.hasUpdate(a2), isTrue);
      expect(map.state.value.hasUpdate(b), isFalse);
      await map.download(a2);
      expect(old.existsSync(), isFalse);
      expect(fileOf('bb').existsSync(), isTrue);
      map.debugReset(const MapState()); // 重開 App、沒有網路
      map.clientFactory = () => MockClient((_) async => throw const SocketException('x'));
      await map.load();
      expect(map.state.value.installed.map((r) => r.id).toSet(), {'aa', 'bb'});
      expect(map.state.value.installedOf('aa')!.version, '20270301');
      expect(map.state.value.catalog.length, 2);
      final gone = fileOf('bb');
      map.remove(b);
      expect(gone.existsSync(), isFalse);
      expect(map.state.value.installed.single.id, 'aa');
    });

    test('tapping more regions while downloading queues them; tapping again removes; errors stop the queue', () async {
      final a = reg('aa', body), b = reg('bb', body), c = reg('cc', body);
      serve({a: body, b: body, c: body});
      await map.refreshCatalog();
      final run = map.download(a);
      await map.download(b);
      await map.download(c);
      expect(map.state.value.queue, ['bb', 'cc']);
      await map.download(b);
      expect(map.state.value.queue, ['cc']);
      await run;
      expect(map.state.value.installed.map((r) => r.id), ['aa', 'cc']);
      expect(map.state.value.busy, isFalse);
      map.clientFactory = () => MockClient((_) async => throw const SocketException('x'));
      final fail = map.download(b);
      await map.download(reg('cc', body, version: '20270301'));
      await fail;
      expect(map.state.value.queue, isEmpty);
      expect(map.state.value.error, isTrue);
    });

    test('resumes a partial file', () async {
      final a = reg('aa', body);
      Directory('${dir.path}/map').createSync();
      File('${dir.path}/map/${a.file}.part').writeAsBytesSync(body.sublist(0, 1200));
      serve({a: body});
      await map.download(a);
      expect(requests.last.headers['Range'], 'bytes=1200-');
      expect(fileOf('aa').readAsBytesSync(), body);
    });

    test('bad checksum is never used and keeps the installed map', () async {
      final a = reg('aa', body);
      serve({a: body});
      await map.download(a);
      final bad = reg('aa', body, version: '20270301', digest: sha([1]));
      serve({bad: body});
      await map.download(bad);
      expect(map.state.value.error, isTrue);
      expect(map.state.value.installedOf('aa')!.version, '20261224');
      expect(fileOf('aa').existsSync(), isTrue);
      expect(Directory('${dir.path}/map').listSync().where((f) => f.path.endsWith('.part')), isEmpty);
    });

    test('file already replaced on the server: asks again and refreshes the list', () async {
      final a = reg('aa', body), a2 = reg('aa', body, version: '20270301');
      serve({a2: body});
      await map.download(a);
      expect(map.state.value.error, isTrue);
      await map.refreshCatalog(quiet: true);
      expect(map.state.value.catalog.single.version, '20270301');
    });

    test('no internet: clear error, not busy; quiet refresh shows nothing', () async {
      map.clientFactory = () => MockClient((_) async => throw const SocketException('x'));
      await map.refreshCatalog(quiet: true);
      expect(map.state.value.message, isNull);
      await map.refreshCatalog();
      expect(map.state.value.error, isTrue);
      await map.download(reg('aa', body));
      expect(map.state.value.busy, isFalse);
      expect(map.state.value.error, isTrue);
    });
  });

  group('portrait', () {
    late StreamController<Position> gps;
    MapCamera? cam;
    String? style;
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      OfflineMapView.debugReset();
      gps = StreamController<Position>.broadcast();
      map.clientFactory = () => MockClient((_) async => throw const SocketException('x'));
      map.debugReset(MapState(installed: [_tw], catalog: [_tw, _jp]), dir: '/data/x');
      OfflineMapView.debugPositions = gps.stream;
      OfflineMapView.debugNight = false;
      OfflineMapView.debugMapBuilder = (s, c) { style = s; cam = c; return const SizedBox.expand(key: ValueKey('fake-map')); };
    });
    tearDown(() {
      OfflineMapView.debugPositions = null;
      OfflineMapView.debugNight = null;
      OfflineMapView.debugMapBuilder = null;
      map.debugReset(const MapState());
      AppLang.instance.debugSet(LangMode.zh);
      gps.close();
      rootBundle.clear();
    });

    Future<ViewerSettings> open(WidgetTester tester, {bool enabled = true, Size size = const Size(390, 844), bool debug = false, bool modern = true}) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(() { tester.view.resetPhysicalSize(); tester.view.resetDevicePixelRatio(); });
      final s = ViewerSettings()..mapEnabled = enabled..debugMode = debug;
      final state = createMockUIState()..modernOverlay = modern;
      await tester.pumpWidget(MaterialApp(theme: ThemeData.dark(),
          home: AugmentedRoadView(uiState: state, settings: s, onExit: () {})));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await tester.pump();
      await tester.pump();
      return s;
    }

    Future<void> close(WidgetTester tester) => tester.pumpWidget(const SizedBox.shrink());

    testWidgets('off by default', (tester) async {
      expect(ViewerSettings().mapEnabled, isFalse);
      await open(tester, enabled: false);
      expect(find.byType(OfflineMapView), findsNothing);
      await close(tester);
    });

    testWidgets('fills the empty area, follows the car, buttons work', (tester) async {
      final s = await open(tester);
      expect(tester.takeException(), isNull);
      final r = tester.getRect(find.byType(OfflineMapView));
      expect(r.height, greaterThan(250));
      expect(r.bottom, lessThan(844 - 64));
      expect(find.text('© OpenStreetMap'), findsOneWidget);
      expect(find.text('GPS 定位中…'), findsOneWidget);
      gps.add(_pos(24.16, 120.65, speed: 12, heading: 45));
      await tester.pump(); await tester.pump();
      expect(find.text('GPS 定位中…'), findsNothing);
      expect(cam!.bearing, 45);
      expect(style, contains('pmtiles://file:///data/x/taiwan-20261224-01234567.pmtiles'));
      expect(style, isNot(contains('__')));
      final z = cam!.zoom;
      await tester.tap(find.byIcon(Icons.add)); await tester.pump();
      expect(cam!.zoom, greaterThan(z));
      await tester.tap(find.byIcon(Icons.navigation)); await tester.pump();
      expect(s.mapHeadingUp, isFalse);
      expect(cam!.bearing, 0);
      gps.add(_pos(10, 10, accuracy: 900)); // 誤差太大：不採用
      await tester.pump();
      expect(cam!.lat, closeTo(24.16, .01));
      await close(tester);
    });

    test('frame color is visible against the map in every palette, day and night', () {
      addTearDown(() => UiPalette.apply('teal'));
      double ratio(Color a, Color b) {
        final x = a.computeLuminance() + .05, y = b.computeLuminance() + .05;
        return x > y ? x / y : y / x;
      }
      for (final p in opPalettes) {
        UiPalette.apply(p.id);
        for (final classic in [false, true]) {
          expect(ratio(OfflineMapView.frameColor(night: false, classic: classic), const Color(0xFFF3F1EC)), greaterThan(2), reason: '${p.id} day');
          expect(ratio(OfflineMapView.frameColor(night: true, classic: classic), const Color(0xFF10161D)), greaterThan(2), reason: '${p.id} night');
        }
      }
    });

    testWidgets('frame in every portrait layout; same gap above and below', (tester) async {
      for (final modern in [true, false]) {
        await open(tester, modern: modern);
        final box = tester.widget<Container>(find.byKey(const ValueKey('map-frame')));
        final border = (box.foregroundDecoration! as BoxDecoration).border! as Border;
        expect(border.top.color, OfflineMapView.frameColor(night: false, classic: !modern));
        expect(tester.takeException(), isNull);
        await close(tester);
      }
    });

    testWidgets('landscape split: camera and card left, map right; trail and zoom survive rotation', (tester) async {
      Future<void> pumpAt(Size size, ViewerSettings s, UIState state) async {
        tester.view.physicalSize = size;
        await tester.pumpWidget(MaterialApp(theme: ThemeData.dark(),
            home: AugmentedRoadView(uiState: state, settings: s, onExit: () {})));
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
        await tester.pump(); await tester.pump();
      }
      tester.view.devicePixelRatio = 1;
      addTearDown(() { tester.view.resetPhysicalSize(); tester.view.resetDevicePixelRatio(); });
      final s = ViewerSettings()..landscapeHud = LandscapeHud.split; // 直向地圖開關沒開也可以用
      for (final modern in [true, false]) {
        final state = createMockUIState()..modernOverlay = modern;
        for (final size in const [Size(844, 390), Size(740, 360), Size(1280, 480), Size(1024, 768)]) {
          await pumpAt(size, s, state);
          expect(tester.takeException(), isNull, reason: '$size modern=$modern');
          final r = tester.getRect(find.byType(OfflineMapView));
          expect(r.left, greaterThan(size.width * .4));
          expect(r.right, greaterThan(size.width - 12));
          expect(r.width, greaterThan(200), reason: '$size');
          // 一律原版介面：車速在道路畫面裡，沒有儀表卡片
          expect(find.byType(DashboardCard), findsNothing, reason: '$size');
          final road = tester.getRect(find.byKey(const ValueKey('split-video')));
          expect(road.right, lessThan(r.left));
          final hud = find.descendant(of: find.byType(HudRenderer), matching: find.text('65'));
          expect(hud, findsOneWidget, reason: '$size');
          expect(road.contains(tester.getCenter(hud)), isTrue);
          // 方向燈：車速左右、同高，不碰到數字和 MAX 框
          expect(find.byType(BlinkerArrow), findsNothing);
          state..leftBlinker = true..rightBlinker = true;
          await pumpAt(size, s, state);
          final arrows = [for (final e in find.byType(BlinkerArrow).evaluate()) tester.getRect(find.byWidget(e.widget))]
            ..sort((a, b) => a.left.compareTo(b.left));
          final num = tester.getRect(hud);
          expect(arrows, hasLength(2));
          expect(arrows[0].left, greaterThan(tester.getRect(find.text('MAX')).right), reason: '$size');
          expect((arrows[0].center.dy - num.center.dy).abs(), lessThan(3));
          expect(arrows[0].center.dx, lessThan(num.center.dx));
          expect(arrows[1].center.dx, greaterThan(num.center.dx));
          expect(tester.takeException(), isNull, reason: '$size');
          state..leftBlinker = false..rightBlinker = false;
        }
        await close(tester);
      }
      final state = createMockUIState()..modernOverlay = true;
      s.mapEnabled = true;
      await pumpAt(const Size(844, 390), s, state);
      final mapState = tester.state(find.byType(OfflineMapView));
      await tester.tap(find.byIcon(Icons.swap_horiz)); await tester.pump();
      expect(s.splitSwapped, isTrue);
      expect(tester.state(find.byType(OfflineMapView)), same(mapState)); // 地圖沒有重新建立
      expect(tester.getRect(find.byType(OfflineMapView)).right, lessThan(tester.getRect(find.byKey(const ValueKey('split-video'))).left + 1));
      expect(tester.takeException(), isNull);
      await tester.tap(find.byIcon(Icons.swap_horiz)); await tester.pump();
      expect(s.splitSwapped, isFalse);
      gps.add(_pos(24.16, 120.65, speed: 12, heading: 45));
      await tester.pump();
      gps.add(_pos(24.161, 120.65, speed: 12, heading: 0));
      await tester.pump();
      await tester.tap(find.byIcon(Icons.add)); await tester.pump();
      final z = cam!.zoom;
      await pumpAt(const Size(390, 844), s, state);
      expect(find.byIcon(Icons.swap_horiz), findsNothing); // 直向沒有交換按鈕
      expect(cam!.zoom, closeTo(z, .01));
      expect(OfflineMapView.trail.points, 2);
      await close(tester);
    });

    testWidgets('trail waits for the opview connection and starts a new line after reconnecting', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);
      final state = createMockUIState()..isConnected = false;
      await tester.pumpWidget(MaterialApp(theme: ThemeData.dark(),
          home: AugmentedRoadView(uiState: state, settings: ViewerSettings()..mapEnabled = true, onExit: () {})));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await tester.pump(); await tester.pump();
      Future<void> fix(double lat) async { gps.add(_pos(lat, 120.65, speed: 12, heading: 0)); await tester.pump(); }
      List<dynamic> lines(String j) => (jsonDecode(j) as Map)['coordinates'] as List;
      final trail = OfflineMapView.trail;
      // 沒連線：地圖照樣跟車，不記路線
      await fix(24.160); await fix(24.161);
      expect(cam!.lat, closeTo(24.161, .001));
      expect(trail.points, 0);
      // 連線：從現在的位置開始
      state.isConnected = true;
      await fix(24.162); await fix(24.163);
      expect(lines(trail.liveJson).single.first[1], closeTo(24.162, 1e-6));
      // 斷線：已畫的保留，不再增加
      state.isConnected = false;
      await fix(24.164);
      expect(trail.points, 2);
      expect(lines(trail.doneJson), hasLength(1));
      // 重新連線：另起一段（相距不到 300 m 也不接直線）
      state.isConnected = true;
      await fix(24.1645); await fix(24.165);
      expect(lines(trail.doneJson), hasLength(1));
      expect(lines(trail.liveJson).single.first[1], closeTo(24.1645, 1e-6));
      expect(tester.takeException(), isNull);
      await close(tester);
    });

    testWidgets('landscape split full screen: no gap at the notch, map controls stay clear of it', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(844, 390);
      tester.view.padding = const FakeViewPadding(left: 47, right: 47);
      addTearDown(tester.view.reset);
      final s = ViewerSettings()..landscapeHud = LandscapeHud.split;
      final state = createMockUIState();
      for (final swapped in [false, true]) {
        s.splitSwapped = swapped;
        await tester.pumpWidget(MaterialApp(theme: ThemeData.dark(), home: AugmentedRoadView(uiState: state, settings: s,
            initialRailVisible: false, onExit: () {})));
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
        await tester.pump(); await tester.pump();
        final video = tester.getRect(find.byKey(const ValueKey('split-video'))), m = tester.getRect(find.byType(OfflineMapView));
        final (l, r) = swapped ? (m, video) : (video, m);
        expect(l.left, 0);
        expect(r.right, 844);
        expect(l.right, r.left); // 中間也沒有縫
        for (final x in [video, m]) { expect((x.top, x.bottom), (0, 390)); }
        final buttons = tester.getRect(find.byIcon(Icons.swap_horiz));
        expect(buttons.right, lessThan(844 - 47));
        expect(tester.getRect(find.text('© OpenStreetMap')).left, greaterThan(swapped ? 47 : m.left));
        expect(tester.getRect(find.byIcon(Icons.fullscreen_exit)).right, lessThan(844 - 47));
        expect(tester.takeException(), isNull);
        await close(tester);
      }
    });

    testWidgets('hidden in pro debug mode, in landscape and when there is no room', (tester) async {
      await open(tester, debug: true);
      expect(find.byType(OfflineMapView), findsNothing);
      await close(tester);
      await open(tester, size: const Size(844, 390));
      expect(find.byType(OfflineMapView), findsNothing);
      await close(tester);
      await open(tester, size: const Size(390, 500));
      expect(find.byType(OfflineMapView), findsNothing);
      expect(tester.takeException(), isNull);
      await close(tester);
    });

    testWidgets('nothing downloaded: suggests the region of the car, no overflow; English too', (tester) async {
      map.debugReset(MapState(catalog: [_tw, _jp]), dir: '/data/x');
      await open(tester);
      expect(find.text('還沒有離線地圖'), findsOneWidget);
      expect(find.text('選擇地區'), findsOneWidget);
      gps.add(_pos(35.68, 139.77));
      await tester.pump(); await tester.pump();
      expect(find.text('下載日本離線地圖？'), findsOneWidget);
      expect(find.textContaining('700 MB'), findsOneWidget);
      AppLang.instance.debugSet(LangMode.en);
      await tester.pump(); await tester.pump();
      expect(find.text('Download the Japan map?'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await close(tester);
    });

    testWidgets('leaving the downloaded area: keeps the map, offers the new region; switches when installed', (tester) async {
      await open(tester);
      gps.add(_pos(35.68, 139.77));
      await tester.pump(); await tester.pump();
      expect(style, contains('taiwan-'));
      expect(find.text('這裡沒有地圖，點這裡下載日本（700 MB）'), findsOneWidget);
      map.state.value = MapState(installed: [_tw, _jp], catalog: [_tw, _jp]);
      await tester.pump(); await tester.pump();
      expect(style, contains('japan-'));
      expect(find.textContaining('這裡沒有地圖'), findsNothing);
      await close(tester);
    });

    testWidgets('area without any map says so', (tester) async {
      await open(tester);
      gps.add(_pos(48.85, 2.35));
      await tester.pump(); await tester.pump();
      expect(find.text('這個地區還沒有地圖'), findsOneWidget);
      await close(tester);
    });

    for (final lang in [LangMode.zh, LangMode.en]) {
      testWidgets('region list: download, update, delete (${lang.name})', (tester) async {
        AppLang.instance.debugSet(lang);
        final newer = _region('taiwan', '台灣', 'Taiwan', [118, 21.5, 122.5, 26.5], version: '20270301', sha: _sha.replaceFirst('0', 'f'));
        map.debugReset(MapState(installed: [_tw], catalog: [newer, _jp]), dir: '/data/x');
        tester.view.physicalSize = const Size(360, 700);
        tester.view.devicePixelRatio = 1;
        addTearDown(() { tester.view.resetPhysicalSize(); tester.view.resetDevicePixelRatio(); });
        await tester.pumpWidget(MaterialApp(theme: ThemeData.dark(), home: const MapRegionsDialog()));
        expect(find.byIcon(Icons.refresh), findsOneWidget);
        expect(find.byIcon(Icons.download), findsOneWidget);
        expect(find.byIcon(Icons.delete_outline), findsOneWidget);
        map.state.value = MapState(installed: [_tw], catalog: [newer, _jp], downloading: 'japan', progress: .4);
        await tester.pump();
        expect(find.textContaining('40%'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('states are grouped under their country', (tester) async {
      MapRegion st(String id, String zh, String en) => MapRegion.fromJson({
        ..._region('us-$id', zh, en, [-120, 30, -110, 40]).toJson(), 'group': {'zh': '美國', 'en': 'United States'}})!;
      final tx = st('texas', '德州', 'Texas'), ca = st('california', '加州', 'California');
      map.debugReset(MapState(installed: [ca], catalog: [_tw, ca, tx]), dir: '/data/x');
      await tester.pumpWidget(MaterialApp(theme: ThemeData.dark(), home: const MapRegionsDialog()));
      expect(find.text('美國加州'), findsOneWidget); // 已下載：列在外面
      expect(find.text('德州'), findsNothing);
      await tester.tap(find.text('美國'));
      await tester.pumpAndSettle();
      expect(find.text('德州'), findsOneWidget);
      expect(tester.takeException(), isNull);
      expect(MapRegion.fromJson(jsonDecode(jsonEncode(tx)))!.groupEn, 'United States');
    });

    testWidgets('settings: switch, direction, file row', (tester) async {
      const channel = MethodChannel('org.dragonpilot.opview/system');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (_) async => null);
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      tester.view.physicalSize = const Size(390, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(() { tester.view.resetPhysicalSize(); tester.view.resetDevicePixelRatio(); });
      final s = ViewerSettings();
      await tester.pumpWidget(MaterialApp(theme: ThemeData.dark(),
          home: ViewerSettingsDialog(settings: s, initialPage: SettingsPage.display)));
      await tester.pump();
      expect(find.text('地圖地區'), findsNothing);
      // 地圖位置：只有橫向 HUD 選「混合」時出現
      expect(find.text('地圖位置'), findsNothing);
      s.setLandscapeHud(LandscapeHud.split);
      await tester.pump();
      expect(find.text('地圖位置'), findsOneWidget);
      expect(find.text('右邊'), findsOneWidget);
      s.setSplitSwapped(true);
      await tester.pump();
      expect(find.text('左邊'), findsOneWidget);
      s.setLandscapeHud(LandscapeHud.off);
      await tester.pump();
      await tester.tap(find.text('下方顯示地圖'));
      await tester.pump();
      expect(s.mapEnabled, isTrue);
      expect(find.text('地圖地區'), findsOneWidget);
      expect(find.text('台灣'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  test('bundled styles are valid json and only use local files', () {
    for (final n in ['day', 'night']) {
      final s = File('assets/map/style_$n.json').readAsStringSync();
      expect(jsonDecode(s), isA<Map>());
      expect(s, isNot(contains('http')));
      // 標籤位置不夠時後面的圖層優先：加油站最優先，再來超市、便利商店
      final ids = [for (final l in (jsonDecode(s) as Map)['layers'] as List) (l as Map)['id']];
      expect(ids.sublist(ids.length - 7), ['shop-parking', 'shop-public', 'shop-police', 'shop-hospital', 'shop-convenience', 'shop-supermarket', 'shop-fuel']);
    }
  });
}
