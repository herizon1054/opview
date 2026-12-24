// 離線地圖的模擬器測試畫面（只給 .github/workflows/map-emulator.yml 用，不會包進正式 APK）
// ignore_for_file: invalid_use_of_visible_for_testing_member
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:opview/common/i18n.dart';
import 'package:opview/selfdrive/ui/onroad/augmented_road_view.dart';
import 'package:opview/selfdrive/ui/onroad/offline_map_view.dart';
import 'package:opview/services/offline_map.dart';
import 'package:opview/services/viewer_settings.dart';

import '../../test/golden/mock_ui_state.dart';

/// 沿一條直線等速行駛
Stream<Position> _drive(double lat, double lon, double heading, double speed) {
  final c = StreamController<Position>.broadcast();
  var i = 0;
  Timer.periodic(const Duration(seconds: 1), (_) {
    final d = speed * i++;
    c.add(Position(
      latitude: lat + d * math.cos(heading * math.pi / 180) / 111320,
      longitude: lon + d * math.sin(heading * math.pi / 180) / 111320 / math.cos(lat * math.pi / 180),
      timestamp: DateTime.now(), accuracy: 5, altitude: 0, altitudeAccuracy: 0,
      heading: heading, headingAccuracy: 1, speed: speed, speedAccuracy: 0));
  });
  return c.stream;
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  AppLang.instance.debugSet(LangMode.zh);
  final settings = ViewerSettings();
  await settings.load();
  settings.setMapEnabled(true);
  await OfflineMap.instance.load();
  final had = OfflineMap.instance.state.value.ready;
  final state = createMockUIState()..modernOverlay = true;

  final phase = ValueNotifier(0);
  void go(int p) {
    debugPrint('MAPDEMO phase $p');
    phase.value = p;
  }

  void setup(int p) {
    // 第一次開（要下載）：1 市區白天、2 高速公路夜晚；第二次開（飛航模式）：0 市區夜晚、3 真的 GPS
    OfflineMapView.debugNight = p == 0 || p == 2;
    OfflineMapView.debugPositions = switch (p) {
      0 || 1 => _drive(24.1640, 120.6415, 122, 13),
      2 => _drive(24.2010, 120.6480, 20, 27),
      _ => null,
    };
  }

  setup(had ? 0 : 1);
  runApp(ValueListenableBuilder(valueListenable: phase, builder: (_, p, __) => MaterialApp(
    debugShowCheckedModeBanner: false, theme: ThemeData.dark(),
    home: AugmentedRoadView(key: ValueKey(p), uiState: state, settings: settings, onExit: () {}))));
  debugPrint('MAPDEMO start installed=$had');
  if (!had) {
    await Future<void>.delayed(const Duration(seconds: 25)); // 先截「下載地圖」畫面
    await OfflineMap.instance.download();
    debugPrint('MAPDEMO download ${OfflineMap.instance.state.value.ready} ${OfflineMap.instance.state.value.message}');
    await Future<void>.delayed(const Duration(seconds: 45));
    setup(2);
    go(2);
  } else {
    await Future<void>.delayed(const Duration(seconds: 45));
    setup(3);
    go(3);
  }
}
