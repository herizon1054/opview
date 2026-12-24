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
import 'package:opview/selfdrive/ui/onroad/offline_map_view.dart';
import 'package:opview/selfdrive/ui/settings/viewer_settings_dialog.dart';
import 'package:opview/services/map_follow.dart';
import 'package:opview/services/offline_map.dart';
import 'package:opview/services/viewer_settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'golden/mock_ui_state.dart';

const _info = MapInfo(version: '20261224', file: 'taiwan-test.pmtiles',
    sha256: '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef', size: 57253984);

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

  test('manifest: file name and checksum must be well formed', () {
    final ok = {'version': '20261224', 'file': 'taiwan-1.pmtiles', 'size': 5, 'sha256': _info.sha256};
    expect(MapInfo.fromJson(ok)?.date, '2026-12-24');
    expect(MapInfo.fromJson({...ok, 'file': '../x.pmtiles'}), isNull);
    expect(MapInfo.fromJson({...ok, 'file': 'a/b.pmtiles'}), isNull);
    expect(MapInfo.fromJson({...ok, 'sha256': 'x'}), isNull);
    expect(MapInfo.fromJson({...ok, 'size': 0}), isNull);
    expect(MapInfo.fromJson('x'), isNull);
  });

  group('download', () {
    late Directory dir;
    final body = List<int>.generate(5000, (i) => i % 251);
    String sha(List<int> b) => sha256.convert(b).toString();
    var requests = <http.BaseRequest>[];
    void serve(List<int> data, {String version = '20261224', String? digest}) {
      requests = [];
      final m = {'version': version, 'file': 'taiwan-$version.pmtiles', 'size': data.length, 'sha256': digest ?? sha(data)};
      map.clientFactory = () => MockClient((r) async {
        requests.add(r);
        if (r.url.toString() == mapManifestUrl) return http.Response(jsonEncode(m), 200);
        final range = r.headers['Range'];
        final from = range == null ? 0 : int.parse(range.substring(6, range.length - 1));
        return http.Response.bytes(data.sublist(from), range == null ? 200 : 206);
      });
    }

    setUp(() {
      dir = Directory.systemTemp.createTempSync('opview_map');
      map.dirFactory = () async => Directory('${dir.path}/map');
      map.state.value = const MapState();
    });
    tearDown(() { map.state.value = const MapState(); dir.deleteSync(recursive: true); });

    test('downloads, verifies, then says up to date; a new version replaces the old file', () async {
      serve(body);
      await map.download();
      expect(map.state.value.ready, isTrue);
      final old = File(map.state.value.path!);
      expect(old.readAsBytesSync(), body);
      await map.download();
      expect(requests.where((r) => r.url.path.endsWith('.pmtiles')).length, 1, reason: '同一版不重新下載');
      final next = body.reversed.toList();
      serve(next, version: '20270301');
      await map.download();
      expect(map.state.value.installed!.version, '20270301');
      expect(old.existsSync(), isFalse);
      await map.remove();
      expect(map.state.value.ready, isFalse);
      expect(Directory('${dir.path}/map').existsSync(), isFalse);
    });

    test('resumes a partial file', () async {
      Directory('${dir.path}/map').createSync();
      File('${dir.path}/map/taiwan-20261224.pmtiles.part').writeAsBytesSync(body.sublist(0, 1200));
      serve(body);
      await map.download();
      expect(requests.last.headers['Range'], 'bytes=1200-');
      expect(File(map.state.value.path!).readAsBytesSync(), body);
    });

    test('bad checksum is never used and keeps the installed map', () async {
      serve(body);
      await map.download();
      serve(body.reversed.toList(), version: '20270301', digest: sha([1]));
      await map.download();
      expect(map.state.value.error, isTrue);
      expect(map.state.value.installed!.version, '20261224');
      expect(File(map.state.value.path!).existsSync(), isTrue);
      expect(Directory('${dir.path}/map').listSync().where((f) => f.path.endsWith('.part')), isEmpty);
    });

    test('no internet: clear error, not busy', () async {
      map.clientFactory = () => MockClient((_) async => throw const SocketException('x'));
      await map.download();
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
      gps = StreamController<Position>.broadcast();
      map.dirFactory = () async => Directory('/nonexistent-opview');
      map.state.value = const MapState(installed: _info, path: '/data/x/taiwan-test.pmtiles');
      OfflineMapView.debugPositions = gps.stream;
      OfflineMapView.debugNight = false;
      OfflineMapView.debugMapBuilder = (s, c) { style = s; cam = c; return const SizedBox.expand(key: ValueKey('fake-map')); };
    });
    tearDown(() {
      OfflineMapView.debugPositions = null;
      OfflineMapView.debugNight = null;
      OfflineMapView.debugMapBuilder = null;
      map.state.value = const MapState();
      AppLang.instance.debugSet(LangMode.zh);
      gps.close();
    });

    Future<ViewerSettings> open(WidgetTester tester, {bool enabled = true, Size size = const Size(390, 844), bool debug = false}) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(() { tester.view.resetPhysicalSize(); tester.view.resetDevicePixelRatio(); });
      final s = ViewerSettings()..mapEnabled = enabled..debugMode = debug;
      final state = createMockUIState()..modernOverlay = true;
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
      expect(style, contains('pmtiles://file:///data/x/taiwan-test.pmtiles'));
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

    testWidgets('no map file: asks to download, no overflow; English too', (tester) async {
      map.state.value = const MapState();
      await open(tester);
      expect(find.text('下載地圖'), findsOneWidget);
      AppLang.instance.debugSet(LangMode.en);
      await tester.pump(); await tester.pump();
      expect(find.text('Download map'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await close(tester);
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
      expect(find.text('地圖檔'), findsNothing);
      await tester.tap(find.text('下方顯示地圖'));
      await tester.pump();
      expect(s.mapEnabled, isTrue);
      expect(find.text('台灣 2026-12-24｜55 MB'), findsOneWidget);
      expect(find.text('更新地圖'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  test('bundled styles are valid json and only use local files', () {
    for (final n in ['day', 'night']) {
      final s = File('assets/map/style_$n.json').readAsStringSync();
      expect(jsonDecode(s), isA<Map>());
      expect(s, isNot(contains('http')));
    }
  });
}
